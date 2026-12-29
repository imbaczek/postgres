"""Compare extended-protocol binary scalar parameters and results with C."""
import struct
import sys
import contextlib
from decimal import Decimal
import json
import re
import socket
import time
from concurrent.futures import ThreadPoolExecutor
from parking_wire import RawConnection, WireError


def frame(kind, body):
    return kind + struct.pack('!I', len(body) + 4) + body


def cycle(conn, frames, with_message=False, *, parameter_description=False, error_fields=(),
          portal_control=False):
    conn.socket.sendall(b''.join(frames) + frame(b'S', b''))
    messages = []
    while True:
        kind, body = conn.receive()
        if kind == b'Z':
            return messages
        if kind == b'E':
            fields = conn.error_fields(body)
            error = (kind, fields.get('C'))
            if with_message:
                error += (fields.get('M'),)
            messages.append(error + tuple(fields.get(field) for field in error_fields))
        elif (kind in (b'D', b'T')
              or (parameter_description and kind == b't')
              or (portal_control and kind in (b'C', b's'))):
            messages.append((kind, body))


def parse(sql, oids=(), name=b''):
    return frame(b'P', name + b'\0' + sql.encode() + b'\0' + struct.pack('!H', len(oids)) +
                 b''.join(struct.pack('!I', x) for x in oids))


def bind(values=(), formats=(), results=(), statement=b'', *, portal=b''):
    body = portal + b'\0' + statement + b'\0' + struct.pack('!H', len(formats))
    body += b''.join(struct.pack('!H', f) for f in formats)
    body += struct.pack('!H', len(values))
    for v in values:
        body += struct.pack('!i', -1 if v is None else len(v))
        if v is not None:
            body += v
    body += struct.pack('!H', len(results))
    body += b''.join(struct.pack('!H', f) for f in results)
    return frame(b'B', body)


def verify_suspended_routine_catalog(
    port, *, private_replacement=False, warm=True, fetch_size=1, nested=False
):
    with contextlib.closing(RawConnection(port, "routine-reader")) as reader, \
            contextlib.closing(RawConnection(port, "routine-writer")) as writer:
        writer.query("CREATE TABLE wire_routine_rows (id integer)")
        writer.query("INSERT INTO wire_routine_rows VALUES (1), (2), (3), (4), (5)")
        writer.query("CREATE TABLE wire_routine_refresh (id integer)")
        writer.query("CREATE TABLE wire_routine_final (id integer)")
        try:
            for language, body in (
                ("sql", "SELECT 1; SELECT x + {}"),
                ("plpgsql", "BEGIN RETURN x + {}; END"),
            ):
                target = "wire_inner_routine" if nested else "wire_runtime_routine"

                def replace(offset, connection=writer):
                    connection.query(
                        f"CREATE OR REPLACE FUNCTION {target}(x integer) RETURNS integer "
                        f"LANGUAGE {language} VOLATILE AS $$ {body.format(offset)} $$"
                    )
                    assert connection.query(f"SELECT {target}(0)") == [[str(offset)]]

                replace(10)
                oid = writer.query(f"SELECT '{target}(integer)'::regprocedure::oid")[0][0]
                try:
                    if nested:
                        writer.query(
                            "CREATE FUNCTION wire_runtime_routine(x integer) RETURNS integer "
                            "LANGUAGE plpgsql VOLATILE AS $$ BEGIN RETURN wire_inner_routine(x); END $$"
                        )
                    if warm:
                        assert reader.query("SELECT wire_runtime_routine(0)") == [["10"]]
                    reader.query("BEGIN")
                    query = "SELECT wire_runtime_routine(id) FROM wire_routine_rows"
                    assert cycle(reader, [parse(query, name=b"routine_query"),
                                          bind(statement=b"routine_query", portal=b"routine_portal",
                                               results=(1,))]) == []
                    execute = frame(b"E", b"routine_portal\0" + struct.pack("!I", fetch_size))

                    def check_rows(*expected):
                        messages = cycle(reader, [execute], with_message=True)
                        assert messages == [
                            (b"D", struct.pack("!Hii", 1, 4, value)) for value in expected
                        ], (language, expected, messages)

                    replace(20)
                    if fetch_size == 2:
                        check_rows(11, 22)
                        replace(30)
                        check_rows(23, 24)
                        continue
                    check_rows(21 if nested else 11)
                    replace(30)
                    # The first cold invocation keeps its input descriptor but accepts invalidation.
                    check_rows(22 if nested else 12 if warm else 32)
                    reader.query("SELECT count(*) FROM wire_routine_refresh")
                    check_rows(33)
                    if private_replacement:
                        replace(40, connection=reader)
                        check_rows(44)
                        reader.query("ROLLBACK")
                        assert reader.query("SELECT wire_runtime_routine(0)") == [["30"]]
                    else:
                        writer.query(f"DROP FUNCTION {target}(integer)")
                        replace(40)
                        check_rows(34)
                        if not nested:
                            reader.query("SELECT count(*) FROM wire_routine_final")
                            assert cycle(reader, [execute], with_message=True) == [
                                (b"E", "XX000", f"cache lookup failed for function {oid}")
                            ]
                finally:
                    reader.query("ROLLBACK")
                    reader.query("DEALLOCATE routine_query")
                    writer.query("DROP FUNCTION IF EXISTS wire_runtime_routine(integer)")
                    if nested:
                        writer.query("DROP FUNCTION IF EXISTS wire_inner_routine(integer)")
        finally:
            writer.query("DROP TABLE wire_routine_rows, wire_routine_refresh, wire_routine_final")


def verify_pseudotype_formats(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for value, input_format, field_length in ((b"", 1, 0), (b"ignored", 0, 0), (None, 1, -1)):
            frames = [parse("SELECT $1", (2278,)), bind((value,), (input_format,), (1,)), execute]
            assert cycle(peer, frames) == [(b"D", struct.pack("!Hi", 1, field_length))]
        for oid, value, input_format, state in (
            (2278, b"x", 1, "22P03"),
            (194, b"x", 1, "0A000"),
            (194, b"x", 0, "0A000"),
        ):
            frames = [parse("SELECT $1", (oid,)), bind((value,), (input_format,), (1,)), execute]
            assert cycle(peer, frames) == [(b"E", state)], (oid, input_format)
        frames = [parse("SELECT $1", (194,)), bind((None,), (1,), (1,)), execute]
        assert cycle(peer, frames) == [(b"D", struct.pack("!Hi", 1, -1))]

        peer.query("CREATE TABLE binary_pseudotype (n integer DEFAULT 4)")
        try:
            sql = (
                "SELECT adbin, pg_get_expr(adbin, adrelid) FROM pg_attrdef "
                "WHERE adrelid = 'binary_pseudotype'::regclass"
            )
            # The binary codec uses each server's own stored node serialization.
            text = cycle(peer, [parse(sql), bind(), execute])
            binary = cycle(peer, [parse(sql), bind(results=(1, 0)), execute])
            assert text == binary and len(binary) == 1 and binary[0][0] == b"D", (text, binary)
            stored, deparsed = peer.data_row(binary[0][1])
            assert stored and deparsed == "4", binary
        finally:
            peer.query("DROP TABLE binary_pseudotype")


def verify_integer_binary_formats(peers):
    execute = frame(b'E', b'\0' + struct.pack('!I', 0))
    for oid, code in ((21, 'h'), (23, 'i'), (20, 'q')):
        width = struct.calcsize(code)
        minimum = -(1 << (width * 8 - 1))
        maximum = -minimum - 1
        for value in (minimum, maximum, None):
            payload = None if value is None else struct.pack('!' + code, value)
            row = struct.pack('!Hi', 1, -1 if payload is None else width) + (payload or b'')
            frames = [parse('SELECT $1', (oid,)), bind((payload,), (1,), (1,)), execute]
            for peer in peers:
                response = cycle(peer, frames, with_message=True)
                assert response == [(b'D', row)], (oid, value, response)
        for size, state in ((width - 1, '08P01'), (width + 1, '22P03')):
            frames = [parse('SELECT $1', (oid,)), bind((bytes(size),), (1,), (1,)), execute]
            for peer in peers:
                assert cycle(peer, frames) == [(b'E', state)], (oid, size)


def verify_record_binary_output(peers):
    def record(*fields):
        return struct.pack("!I", len(fields)) + b"".join(
            struct.pack("!Ii", oid, -1 if value is None else len(value)) + (value or b"")
            for oid, value in fields
        )

    execute = frame(b"E", bytes(5))
    wide_text = "a" * 6000
    int4_array = struct.pack("!8i", 1, 1, 23, 2, 1, 4, 42, -1)
    for sql, payload in (
        ("SELECT ROW()", record()),
        ("SELECT ROW(42, 'x'::text, NULL::bigint)",
         record((23, struct.pack("!i", 42)), (25, b"x"), (20, None))),
        ("SELECT ROW(ROW('é', NULL), true)",
         record((2249, record((705, "é".encode()), (705, None))), (16, bytes([1])))),
        ("SELECT ROW(ARRAY[42, NULL])", record((1007, int4_array))),
        (f"SELECT ROW('{wide_text}'::text)", record((25, wide_text.encode()))),
    ):
        frames = [parse(sql), bind(results=(1,)), execute]
        row = struct.pack("!Hi", 1, len(payload)) + payload
        for peer in peers:
            assert cycle(peer, frames, with_message=True) == [(b"D", row)], sql
    for peer in peers:
        assert cycle(peer, [parse("SELECT $1", (2249,)), bind((None,), (1,), (1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, -1))
        ]
        assert cycle(peer, [parse("SELECT $1", (2249,)), bind((record(),), (1,)), execute]) == [
            (b"E", "0A000")
        ]


def verify_float_binary_formats(peers):
    execute = frame(b'E', bytes(5))
    cases = (
        (700, 4, (0x3fc00000, 0x80000000, 0x00000001, 0xff800000, 0x7fc01234)),
        (701, 8, (0x3ff8000000000000, 0x8000000000000000, 0x0000000000000001,
                  0xfff0000000000000, 0x7ff8000000001234)),
    )
    for oid, width, values in cases:
        for bits in (*values, None):
            payload = None if bits is None else bits.to_bytes(width, 'big')
            row = struct.pack('!Hi', 1, -1 if payload is None else width) + (payload or b'')
            frames = [parse('SELECT $1', (oid,)), bind((payload,), (1,), (1,)), execute]
            for peer in peers:
                assert cycle(peer, frames, with_message=True) == [(b'D', row)], (oid, bits)
        for size, state in ((width - 1, '08P01'), (width + 1, '22P03')):
            frames = [parse('SELECT $1', (oid,)), bind((bytes(size),), (1,)), execute]
            for peer in peers:
                assert cycle(peer, frames) == [(b'E', state)], (oid, size)


def verify_temporal_binary_formats(peers):
    execute = frame(b'E', bytes(5))
    date_low, date_high = -2451545, 2147483493 - 2451545
    timestamp_low, timestamp_high = -211813488000000000, 9223371331199999999
    day = 86400000000
    cases = (
        (1082, 'i', (date_low, -1, 0, date_high, -(1 << 31), (1 << 31) - 1),
         (date_low - 1, date_high + 1)),
        (1083, 'q', (0, 1, day - 1, day), (-1, day + 1)),
        (1266, 'qi', ((0, 0), (day, -57599), (1, 57599)), ((-1, 0),)),
        (1186, 'qii', ((-1234, 7, -2), ((1 << 63) - 1, (1 << 31) - 1, (1 << 31) - 1),
                       (-(1 << 63), -(1 << 31), -(1 << 31))), ()),
        *((oid, 'q', (timestamp_low, -1, 0, timestamp_high, -(1 << 63), (1 << 63) - 1),
           (timestamp_low - 1, timestamp_high + 1)) for oid in (1114, 1184)),
    )
    for oid, code, valid, invalid in cases:
        width = struct.calcsize('!' + code)

        def encode(value):
            fields = value if isinstance(value, tuple) else (value,)
            return struct.pack('!' + code, *fields)

        for value in (*valid, None):
            payload = None if value is None else encode(value)
            row = struct.pack('!Hi', 1, -1 if payload is None else width) + (payload or b'')
            frames = [parse('SELECT $1', (oid,)), bind((payload,), (1,), (1,)), execute]
            for peer in peers:
                assert cycle(peer, frames, with_message=True) == [(b'D', row)], (oid, value)
        errors = [(bytes(width - 1), '08P01'), (bytes(width + 1), '22P03')]
        errors.extend((encode(value), '22008') for value in invalid)
        errors.extend((encode(value) + b'\0', '22008') for value in invalid)
        if oid == 1266:
            errors.extend((encode((0, zone)), '22009') for zone in (-57600, 57600))
            errors.append((encode((0, 57600)) + b'\0', '22009'))
            errors.append((struct.pack('!q', -1), '22008'))
        for payload, state in errors:
            frames = [parse('SELECT $1', (oid,)), bind((payload,), (1,), (1,)), execute]
            for peer in peers:
                assert cycle(peer, frames) == [(b'E', state)], (oid, payload, state)


def verify_bit_and_unsigned_binary_formats(peers):
    execute = frame(b'E', bytes(5))
    cases = {
        1560: [(b'\0\0\0\0', b'\0\0\0\0'), (b'\0\0\0\x08\xa5', b'\0\0\0\x08\xa5'),
               (b'\0\0\0\x09\xa5\xff', b'\0\0\0\x09\xa5\x80')],
    }
    for oid, width in ((28, 4), (3220, 8), (6437, 8)):
        top = 1 << (width * 8 - 1)
        fields = [bits.to_bytes(width, 'big') for bits in (0, 1, top, 2 * top - 1)]
        cases[oid] = [(field, field) for field in fields]
    for oid, values in cases.items():
        for payload, expected in [*values, (None, None)]:
            row = struct.pack('!Hi', 1, -1 if expected is None else len(expected)) + (expected or b'')
            frames = [parse('SELECT $1', (oid,)), bind((payload,), (1,), (1,)), execute]
            for peer in peers:
                assert cycle(peer, frames, with_message=True) == [(b'D', row)], (oid, payload)
    errors = (
        (1560, b'\0\0\0', '08P01'),
        (1560, b'\0\0\0\x09\xa5', '08P01'),
        (1560, b'\0\0\0\x01\x80\x00', '22P03'),
        (1560, b'\xff\xff\xff\xff', '22P03'),
        (1560, b'\x7f\xff\xff\xff', '22P03'),
        (3220, bytes(7), '08P01'),
        (3220, bytes(9), '22P03'),
        (6437, bytes(7), '08P01'),
        (6437, bytes(9), '22P03'),
        (28, bytes(3), '08P01'),
        (28, bytes(5), '22P03'),
    )
    for oid, payload, state in errors:
        frames = [parse('SELECT $1', (oid,)), bind((payload,), (1,)), execute]
        for peer in peers:
            assert cycle(peer, frames) == [(b'E', state)], (oid, payload, state)


def verify_collation_for_metadata(peers):
    statement = b"collation_parameter"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    row_description = struct.pack("!H", 1) + b"chosen\0" + struct.pack(
        "!IhIhih", 0, 0, 25, -1, -1, 0
    )
    for peer in peers:
        for expression, input_oid, expected in (
            ('$1::text COLLATE "C"', 25, b'"C"'),
            ('$1::name', 19, b'"C"'),
            ('$1::text', 25, b'"default"'),
        ):
            for oids in ((), (0,)):
                sql = f"SELECT COLLATION FOR ({expression}) AS chosen"
                assert cycle(peer, [parse(sql, oids, statement), describe],
                             parameter_description=True) == [
                    (b"t", struct.pack("!HI", 1, input_oid)),
                    (b"T", row_description),
                ]
                for value, input_format, result_format in ((b"x", 0, 0), (b"x", 1, 1), (None, 1, 1)):
                    assert cycle(peer, [bind((value,), (input_format,), (result_format,), statement),
                                        execute]) == [(b"D", struct.pack("!Hi", 1, len(expected)) + expected)]
                assert cycle(peer, [close]) == []
        assert cycle(peer, [parse("SELECT COLLATION FOR ($1)")]) == [(b"E", "42P18")]


def verify_derived_collations(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for expression, expected in (
            ("""CASE 'a' COLLATE "C" WHEN 'a' THEN 'x'::text END""", b'"default"'),
            ("""btrim((ROW('x'::text COLLATE "C")).f1,
                      'y'::text COLLATE "default")""", b'"default"'),
            ("""(ARRAY[ARRAY['x' COLLATE "C"], ARRAY['y']])[3][1]""", b'"C"'),
            ("""(SELECT min(v COLLATE "C") OVER (ORDER BY v COLLATE "default")
                 FROM (VALUES ('a'), ('b')) AS s(v) LIMIT 1)""", b'"C"'),
            ("""(SELECT v FROM ((VALUES ('a' COLLATE "C"))
                 UNION ALL SELECT 'b' COLLATE "default") s(v) LIMIT 1)""", b'"default"'),
        ):
            expected_row = struct.pack("!Hi", 1, len(expected)) + expected
            assert cycle(peer, [parse(f"SELECT COLLATION FOR ({expression})"),
                                bind(results=(1,)), execute]) == [(b"D", expected_row)]
        for sql in (
            """SELECT coalesce('x' COLLATE "C", 'y' COLLATE "default")""",
            """SELECT coalesce('x' COLLATE "C", 'y' COLLATE "POSIX")""",
            """SELECT 'x' COLLATE "C" UNION ALL SELECT 'y' COLLATE "default" """,
        ):
            assert cycle(peer, [parse(sql)]) == [(b"E", "42P21")]
        assert cycle(peer, [parse("""
            SELECT COLLATION FOR (coalesce(
                (SELECT 'x'::text COLLATE "POSIX"),
                (SELECT 'y'::text COLLATE "C")
            ))
        """), bind(results=(1,)), execute]) == [(b"D", struct.pack("!Hi", 1, -1))]
        source = """FROM (SELECT 'x'::text COLLATE "POSIX" AS a,
                                 'y'::text COLLATE "C" AS b) AS s"""
        for sql in (
            f"SELECT coalesce(a,b) AS v {source} ORDER BY v",
            f"SELECT count(*) {source} GROUP BY coalesce(a,b)",
            f"SELECT DISTINCT coalesce(a,b) {source}",
            f"SELECT row_number() OVER (PARTITION BY coalesce(a,b)) {source}",
            f"SELECT string_agg(a, ',' ORDER BY coalesce(a,b)) {source}",
        ):
            assert cycle(peer, [parse(sql)]) == [(b"E", "42P21")]
        assert cycle(peer, [
            parse(f'''SELECT coalesce(a,b) {source} ORDER BY coalesce(a,b) COLLATE "C"'''),
            bind(results=(1,)), execute,
        ]) == [(b"D", struct.pack("!Hi", 1, 1) + b"x")]


def verify_comparison_collations(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert cycle(peer, [parse("""SELECT 'x' COLLATE "POSIX" = 'y' COLLATE "C" """)]) == [
            (b"E", "42P21")
        ]
        source = """FROM (SELECT 'x'::text COLLATE "POSIX" AS a,
                                 'y'::text COLLATE "C" AS b) AS s"""
        for expression in ("a = b", "a < b", "a IS DISTINCT FROM b"):
            assert cycle(peer, [parse(f"SELECT {expression} {source}")]) == []
            assert cycle(peer, [bind(results=(1,)), execute]) == [(b"E", "42P22")]
        for expression in ("substring(a, b)", "substring(a FROM b)"):
            assert cycle(peer, [parse(f"SELECT {expression} {source}")]) == []
            messages = cycle(peer, [bind(), execute], with_message=True)
            assert messages == [
                (b"E", "42P22", "could not determine which collation to use for regular expression")
            ], messages
        for expression, expected in (
            ('substring(a COLLATE "C", b)', struct.pack("!Hi", 1, -1)),
            ("substring(a SIMILAR b ESCAPE '#')", struct.pack("!Hi", 1, -1)),
            ('substring(a, (SELECT NULL::text COLLATE "C"))', struct.pack("!Hi", 1, -1)),
            ("substring(a, 'x')", struct.pack("!Hi", 1, 1) + b"x"),
        ):
            assert cycle(peer, [
                parse(f"SELECT {expression} {source}"), bind(), execute,
            ]) == [(b"D", expected)], expression
        for expression, expected in (
            ("""a COLLATE "C" < b""", struct.pack("!HiB", 1, 1, 1)),
            ("CASE WHEN false THEN a = b ELSE true END", struct.pack("!HiB", 1, 1, 1)),
            ("""a = (SELECT NULL::text COLLATE "C")""", struct.pack("!Hi", 1, -1)),
        ):
            assert cycle(peer, [parse(f"SELECT {expression} {source}"),
                                bind(results=(1,)), execute]) == [(b"D", expected)]


def verify_projected_key_collations(peers):
    execute = frame(b"E", bytes(5))
    select = """
        SELECT v FROM (
            SELECT a AS v FROM (VALUES ('x'::text COLLATE "C"), ('z')) t(a)
            UNION ALL
            SELECT b FROM (VALUES ('y'::text COLLATE "POSIX")) u(b)
        ) s
    """
    for peer in peers:
        assert cycle(peer, [parse(select + " ORDER BY v")]) == []
        messages = cycle(peer, [bind(), execute], with_message=True)
        assert messages == [
            (b"E", "42P22", "could not determine which collation to use for string comparison")
        ], messages
        assert cycle(peer, [parse(select + " ORDER BY v LIMIT 0"), bind(), execute]) == []
        assert cycle(peer, [
            parse(select + ' ORDER BY v COLLATE "C"'), bind(), execute,
        ]) == [(b"D", struct.pack("!Hi", 1, 1) + value) for value in (b"x", b"y", b"z")]
        assert cycle(peer, [parse(select + " GROUP BY v")]) == []
        messages = cycle(peer, [bind(), execute], with_message=True)
        assert messages == [
            (b"E", "42P22", "could not determine which collation to use for string hashing")
        ], messages
        assert cycle(peer, [parse(select + " GROUP BY v LIMIT 0"), bind(), execute]) == []
        sorted_group = select.replace("SELECT v FROM", "SELECT v, sum(1 ORDER BY 1) FROM", 1)
        assert cycle(peer, [parse(sorted_group + " GROUP BY v")]) == []
        messages = cycle(peer, [bind(), execute], with_message=True)
        assert messages == [
            (b"E", "42P22", "could not determine which collation to use for string comparison")
        ], messages
        grouped = select.replace("SELECT v FROM", 'SELECT v COLLATE "C" FROM', 1)
        assert cycle(peer, [
            parse(grouped + " GROUP BY 1 ORDER BY 1"), bind(), execute,
        ]) == [(b"D", struct.pack("!Hi", 1, 1) + value) for value in (b"x", b"y", b"z")]
        distinct = select.replace("SELECT v FROM", "SELECT DISTINCT v FROM", 1)
        for suffix, operation in (("", "hashing"), (" ORDER BY v", "comparison")):
            assert cycle(peer, [parse(distinct + suffix)]) == []
            messages = cycle(peer, [bind(), execute], with_message=True)
            assert messages == [
                (b"E", "42P22", f"could not determine which collation to use for string {operation}")
            ], messages
        for suffix in (" LIMIT 0", " WHERE false"):
            assert cycle(peer, [parse(distinct + suffix), bind(), execute]) == []
        ordered_distinct = distinct.replace("DISTINCT v", "DISTINCT length(v), v", 1)
        assert cycle(peer, [parse(ordered_distinct + " WHERE false ORDER BY 1")]) == []
        messages = cycle(peer, [bind(), execute], with_message=True)
        assert messages == [
            (b"E", "42P22", "could not determine which collation to use for string comparison")
        ], messages
        duplicates = grouped.replace("SELECT", "SELECT DISTINCT", 1).replace("('z')", "('x')")
        assert cycle(peer, [
            parse(duplicates + " ORDER BY 1"), bind(), execute,
        ]) == [(b"D", struct.pack("!Hi", 1, 1) + value) for value in (b"x", b"y")]
        for arm in ("SELECT 'x'", "SELECT 'x'::text", """SELECT 'x' COLLATE "POSIX" """):
            assert cycle(peer, [
                parse(select + " UNION " + arm + " ORDER BY 1"), bind(), execute,
            ]) == [(b"D", struct.pack("!Hi", 1, 1) + value) for value in (b"x", b"y", b"z")]
        assert cycle(peer, [parse(select + " UNION " + select)]) == []
        messages = cycle(peer, [bind(), execute], with_message=True)
        assert messages == [
            (b"E", "42P22", "could not determine which collation to use for string hashing")
        ], messages
        varchar = select.replace("::text", "::varchar")
        for left, right in ((varchar, select), (select, varchar)):
            assert cycle(peer, [
                parse(left + " UNION " + right + " ORDER BY 1"), bind(), execute,
            ]) == [(b"D", struct.pack("!Hi", 1, 1) + value) for value in (b"x", b"y", b"z")]
        assert cycle(peer, [parse(select.replace("UNION ALL", "UNION"))]) == [(b"E", "42P21")]
        compound = select.replace("SELECT v FROM", "SELECT v || '!'::text FROM", 1)
        assert cycle(peer, [
            parse(compound + " GROUP BY 1 ORDER BY 1"), bind(), execute,
        ]) == [(b"D", struct.pack("!Hi", 1, 2) + value) for value in (b"x!", b"y!", b"z!")]
        for expression in (
            "v = 'x'::text", "v = 'x'", "v LIKE 'x'", "(v, 1) = ('x', 1)",
            "v = ANY ('{x}')", "v LIKE ALL ('{x}')",
        ):
            compared = select.replace("SELECT v FROM", f"SELECT {expression} FROM", 1)
            assert cycle(peer, [
                parse(compared), bind(results=(1,)), execute,
            ]) == [(b"D", struct.pack("!HiB", 1, 1, value)) for value in (1, 0, 0)], expression
        arrays = (select.replace("SELECT v FROM", "SELECT 'x' = ANY (v) FROM", 1)
                        .replace("'x'::text", "ARRAY['x']")
                        .replace("('z')", "(ARRAY['z'])")
                        .replace("'y'::text", "ARRAY['y']"))
        assert cycle(peer, [
            parse(arrays), bind(results=(1,)), execute,
        ]) == [(b"D", struct.pack("!HiB", 1, 1, value)) for value in (1, 0, 0)]
        compared = select.replace("SELECT v FROM", "SELECT v = v FROM", 1)
        assert cycle(peer, [parse(compared)]) == []
        assert cycle(peer, [bind(), execute]) == [(b"E", "42P22")]
        lower = select.replace("SELECT v FROM", "SELECT lower(v) FROM", 1)
        assert cycle(peer, [parse(lower + " GROUP BY 1")]) == []
        messages = cycle(peer, [bind(), execute], with_message=True)
        assert messages == [
            (b"E", "42P22", "could not determine which collation to use for lower() function")
        ], messages
        overridden = lower.replace("lower(v)", 'lower(v COLLATE "C")')
        assert cycle(peer, [
            parse(overridden + " ORDER BY 1"), bind(), execute,
        ]) == [(b"D", struct.pack("!Hi", 1, 1) + value) for value in (b"x", b"y", b"z")]
        null_inputs = lower.replace("'x'::text", "NULL::text").replace(
            "'y'::text", "NULL::text").replace("('z')", "(NULL)")
        assert cycle(peer, [
            parse(null_inputs + " GROUP BY 1"), bind(), execute,
        ]) == [(b"D", struct.pack("!Hi", 1, -1))]
        for expression, suffix in (
            ("string_agg(v, ',' ORDER BY v)", ""),
            ("string_agg(v, ',' ORDER BY v)", " WHERE false"),
            ("string_agg((1 / (length(v) - length(v)))::text, ',' ORDER BY v)", ""),
            ("string_agg((1 / (length(v) - length(v)))::text, ',' ORDER BY v)", " GROUP BY length(v)"),
            ("count(DISTINCT v)", ""),
        ):
            aggregate = select.replace("SELECT v FROM", f"SELECT {expression} FROM", 1)
            assert cycle(peer, [parse(aggregate + suffix)]) == []
            messages = cycle(peer, [bind(), execute], with_message=True)
            assert messages == [
                (b"E", "42P22", "could not determine which collation to use for string comparison")
            ], messages
        aggregate = select.replace("SELECT v FROM", "SELECT string_agg(v, ',' ORDER BY v) FROM", 1)
        assert cycle(peer, [parse(aggregate + " LIMIT 0"), bind(), execute]) == []
        explicit = aggregate.replace("ORDER BY v", 'ORDER BY v COLLATE "C"')
        assert cycle(peer, [parse(explicit), bind(), execute]) == [
            (b"D", struct.pack("!Hi", 1, 5) + b"x,y,z")
        ]
        array_keys = (aggregate.replace("string_agg(v,", "string_agg(v[1],", 1)
                               .replace("'x'::text", "ARRAY['x']")
                               .replace("('z')", "(ARRAY['z'])")
                               .replace("'y'::text", "ARRAY['y']"))
        for sql in (array_keys, array_keys.replace("string_agg(v[1], ',' ORDER BY v)", "v", 1)
                                          + " ORDER BY v LIMIT 1"):
            assert cycle(peer, [parse(sql)]) == []
            assert cycle(peer, [bind(), execute]) == [(b"E", "42P22")]
        null_keys = array_keys.replace("ARRAY['x']", "ARRAY[NULL::text]").replace(
            "ARRAY['y']", "ARRAY[NULL::text]").replace("ARRAY['z']", "ARRAY[NULL::text]")
        for sql in (array_keys + " WHERE false", null_keys):
            assert cycle(peer, [parse(sql), bind(), execute]) == [(b"D", struct.pack("!Hi", 1, -1))]


def verify_array_comparison_collations(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert cycle(peer, [parse(
            """SELECT 'x' COLLATE "C" = ANY ('{x}' COLLATE "POSIX")"""
        )]) == [(b"E", "42P21")]
        for expression in (
            """'x' = ANY ('{x}' COLLATE "POSIX")""",
            """1 = ANY ('{1}' COLLATE "POSIX")""",
        ):
            assert cycle(peer, [
                parse("SELECT " + expression), bind(results=(1,)), execute,
            ]) == [(b"D", struct.pack("!HiB", 1, 1, 1))], expression
        source = """FROM (SELECT 'x'::text COLLATE "POSIX" AS a,
                                 ARRAY['x'::text] COLLATE "C" AS b,
                                 ARRAY[]::text[] COLLATE "C" AS empty_b,
                                 ARRAY[NULL::text] COLLATE "C" AS null_b) AS s"""
        for expression, expected in (
            ("a = ANY (b)", [(b"E", "42P22")]),
            ("a LIKE ALL (b)", [(b"E", "42P22")]),
            ("a = ANY (empty_b)", [(b"D", struct.pack("!HiB", 1, 1, 0))]),
            ("a <> ALL (empty_b)", [(b"D", struct.pack("!HiB", 1, 1, 1))]),
            ("a = ANY (null_b)", [(b"D", struct.pack("!Hi", 1, -1))]),
            ('''a COLLATE "C" = ANY (b)''', [(b"D", struct.pack("!HiB", 1, 1, 1))]),
        ):
            assert cycle(peer, [parse(f"SELECT {expression} {source}")]) == []
            assert cycle(peer, [bind(results=(1,)), execute]) == expected
        assert cycle(peer, [parse("""
            SELECT 'x' COLLATE "POSIX" = ANY (ARRAY['x'::text] COLLATE "C")
        """)]) == [(b"E", "42P21")]


def verify_subquery_comparison_collations(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        source = """FROM (SELECT n::text COLLATE "POSIX" AS a
                          FROM generate_series(1,1) AS g(n)) AS s"""
        for expression, expected in (
            ("""a < ANY (SELECT '2'::text COLLATE "C")""", [(b"E", "42P22")]),
            ("""a LIKE ALL (SELECT '1'::text COLLATE "C")""", [(b"E", "42P22")]),
            ("""a COLLATE "C" = ANY (SELECT '1'::text COLLATE "C")""",
             [(b"D", struct.pack("!HiB", 1, 1, 1))]),
            ("""a < ANY (SELECT '2'::text COLLATE "C" WHERE false)""",
             [(b"D", struct.pack("!HiB", 1, 1, 0))]),
            ("""a < ANY (SELECT NULL::text COLLATE "C")""",
             [(b"D", struct.pack("!Hi", 1, -1))]),
        ):
            assert cycle(peer, [parse(f"SELECT {expression} {source}")]) == []
            assert cycle(peer, [bind(results=(1,)), execute]) == expected


def verify_row_comparison_collations(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        source = """FROM (SELECT n AS k, n::text COLLATE "POSIX" AS a,
                                 n::text COLLATE "C" AS b
                          FROM generate_series(1,1) AS g(n)) AS s"""
        for expression, expected in (
            ("ROW(k,a) = ROW(2,b)", [(b"D", struct.pack("!HiB", 1, 1, 0))]),
            ("ROW(k,a) < ROW(2,b)", [(b"D", struct.pack("!HiB", 1, 1, 1))]),
            ("ROW(k,a) = ROW(1,b)", [(b"E", "42P22")]),
            ("ROW(k,a) < ROW(1,b)", [(b"E", "42P22")]),
        ):
            assert cycle(peer, [parse(f"SELECT {expression} {source}")]) == []
            assert cycle(peer, [bind(results=(1,)), execute]) == expected
        assert cycle(peer, [parse("""
            SELECT ROW(1,'x' COLLATE "POSIX") = ROW(2,'y' COLLATE "C")
        """)]) == [(b"E", "42P21")]


def verify_pattern_collations(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        source = """FROM (SELECT 'x'::text COLLATE "POSIX" AS a,
                                 'x'::text COLLATE "C" AS b) AS s"""
        for operator, operation in (
            ("LIKE", "LIKE"), ("NOT ILIKE", "ILIKE"),
            ("~", "regular expression"), ("!~*", "regular expression"),
        ):
            assert cycle(peer, [parse(
                f'''SELECT 'x' COLLATE "POSIX" {operator} 'x' COLLATE "C"'''
            )]) == [(b"E", "42P21")]
            assert cycle(peer, [parse(f"SELECT a {operator} b {source}")]) == []
            assert cycle(peer, [bind(), execute], with_message=True) == [
                (b"E", "42P22", f"could not determine which collation to use for {operation}")
            ]
        assert cycle(peer, [
            parse(f'''SELECT a COLLATE "C" LIKE b {source}'''),
            bind(results=(1,)), execute,
        ]) == [(b"D", struct.pack("!HiB", 1, 1, 1))]
        assert cycle(peer, [
            parse(f'''SELECT a ~ (SELECT NULL::text COLLATE "C") {source}'''),
            bind(results=(1,)), execute,
        ]) == [(b"D", struct.pack("!Hi", 1, -1))]


def verify_bitwise_parameter_inference(peers):
    statement = b"bitwise_parameter"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    for peer in peers:
        for expression, expected in (
            ("B'11001' & $1", 0x88),
            ("$1 | B'11001'", 0xE8),
            ("B'11001' OPERATOR(pg_catalog.#) $1", 0x60),
            ("B'11001'::varbit & $1", 0x88),
        ):
            messages = cycle(peer, [parse("SELECT " + expression, name=statement), describe],
                             parameter_description=True)
            assert messages[0] == (b"t", struct.pack("!HI", 1, 1560)), messages
            for argument, result in (
                (struct.pack("!IB", 5, 0xA8), [(b"D", struct.pack("!HiIB", 1, 5, 5, expected))]),
                (None, [(b"D", struct.pack("!Hi", 1, -1))]),
                (struct.pack("!IB", 4, 0xA0), [(b"E", "22026")]),
            ):
                assert cycle(peer, [bind((argument,), (1,), (1,), statement), execute]) == result
            assert cycle(peer, [close]) == []
        assert cycle(peer, [parse("SELECT $1 & $2")]) == [(b"E", "42725")]
        for operator, positive, negative in (("<<", 0x90, 0x60), (">>", 0x60, 0x90)):
            messages = cycle(
                peer, [parse(f"SELECT B'11001' OPERATOR(pg_catalog.{operator}) $1", name=statement), describe],
                parameter_description=True,
            )
            assert messages[0] == (b"t", struct.pack("!HI", 1, 23)), messages
            for count, packed in ((1, positive), (-1, negative), (0, 0xC8), (5, 0), (-2147483648, 0)):
                argument = struct.pack("!i", count)
                result = [(b"D", struct.pack("!HiIB", 1, 5, 5, packed))]
                assert cycle(peer, [bind((argument,), (1,), (1,), statement), execute]) == result
            assert cycle(peer, [bind((None,), (1,), (1,), statement), execute]) == [
                (b"D", struct.pack("!Hi", 1, -1))
            ]
            assert cycle(peer, [close]) == []
        assert cycle(peer, [parse("SELECT B'1' << 1::bigint")]) == [(b"E", "42883")]
        messages = cycle(peer, [parse("SELECT ~$1", (1560,), name=statement), describe],
                         parameter_description=True)
        assert messages[0] == (b"t", struct.pack("!HI", 1, 1560)), messages
        for width, input_byte, expected in ((5, 0xA8, 0x50), (8, 0x00, 0xFF)):
            argument = struct.pack("!IB", width, input_byte)
            assert cycle(peer, [bind((argument,), (1,), (1,), statement), execute]) == [
                (b"D", struct.pack("!HiIB", 1, 5, width, expected))
            ]
        assert cycle(peer, [bind((None,), (1,), (1,), statement), execute]) == [
            (b"D", struct.pack("!Hi", 1, -1))
        ]
        assert cycle(peer, [close]) == []
        assert cycle(peer, [parse("SELECT ~$1")]) == [(b"E", "42725")]


def verify_bit_logical_catalog_calls(peers):
    statement = b"bit_logical_call"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    row_description = b"\0\1result\0" + struct.pack("!IhIhih", 0, 0, 1560, -1, -1, 0)
    for peer in peers:
        for op, name, source, op_oid, proc_oid, description, packed in (
            ("&", "bitand", "bit_and", 1791, 1673, "bitwise and", 0x88),
            ("|", "bitor", "bit_or", 1792, 1674, "bitwise or", 0xE8),
            ("#", "bitxor", "bitxor", 1793, 1675, "bitwise exclusive or", 0x60),
        ):
            rows = peer.query(
                "SELECT o.oid, o.oprleft::oid, o.oprright::oid, o.oprresult::oid, o.oprcom::oid, "
                "p.oid, p.proname, p.prosrc, p.proisstrict, p.provolatile, "
                "obj_description(o.oid, 'pg_operator'), obj_description(p.oid, 'pg_proc') "
                "FROM pg_operator o JOIN pg_proc p ON o.oprcode::oid=p.oid "
                f"WHERE o.oid = to_regoperator('pg_catalog.{op}(bit,bit)')::oid "
                f"AND p.oid = to_regprocedure('pg_catalog.{name}(bit,bit)')::oid"
            )
            assert rows == [[str(op_oid), "1560", "1560", "1560", str(op_oid), str(proc_oid),
                             name, source, "t", "i", description, f"implementation of {op} operator"]], rows
            messages = cycle(peer, [parse(f"SELECT pg_catalog.{name}($1,$2) AS result", name=statement),
                                    describe], parameter_description=True)
            assert messages == [
                (b"t", struct.pack("!HII", 2, 1560, 1560)), (b"T", row_description)
            ], messages
            left = struct.pack("!IB", 5, 0xC8)
            right = struct.pack("!IB", 5, 0xA8)
            row = (b"D", struct.pack("!HiIB", 1, 5, 5, packed))
            for args, result in (
                ((left, right), row),
                ((None, right), (b"D", struct.pack("!Hi", 1, -1))),
                ((left, struct.pack("!IB", 4, 0xA0)),
                 (b"E", "22026", f"cannot {name[3:].upper()} bit strings of different sizes")),
                ((right, left), row),
            ):
                assert cycle(peer, [bind(args, (1,), (1,), statement), execute],
                             with_message=True) == [result]
            assert cycle(peer, [close]) == []


def verify_bit_shift_catalog_calls(peers):
    statement = b"bit_shift_call"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    row_description = b"\0\1shifted\0" + struct.pack("!IhIhih", 0, 0, 1560, -1, -1, 0)
    for peer in peers:
        for operator, name, oid, proc_oid, direction, positive, negative in (
            ("<<", "bitshiftleft", 1795, 1677, "left", 0x90, 0x60),
            (">>", "bitshiftright", 1796, 1678, "right", 0x60, 0x90),
        ):
            rows = peer.query(
                "SELECT o.oid, o.oprleft::oid, o.oprright::oid, o.oprresult::oid, "
                "p.oid, p.proname, p.proisstrict, p.provolatile, "
                "obj_description(o.oid, 'pg_operator'), obj_description(p.oid, 'pg_proc') "
                "FROM pg_operator o JOIN pg_proc p ON o.oprcode::oid=p.oid "
                f"WHERE o.oid = to_regoperator('pg_catalog.{operator}(bit,integer)')::oid"
            )
            assert rows == [[str(oid), "1560", "23", "1560", str(proc_oid), name,
                             "t", "i", f"bitwise shift {direction}", f"implementation of {operator} operator"]], rows
            messages = cycle(peer, [parse(f"SELECT pg_catalog.{name}($1,$2) AS shifted", name=statement),
                                    describe], parameter_description=True)
            assert messages == [
                (b"t", struct.pack("!HII", 2, 1560, 23)), (b"T", row_description)
            ], messages
            bits = struct.pack("!IB", 5, 0xC8)
            for count, packed in ((1, positive), (-1, negative), (0, 0xC8), (-2147483648, 0)):
                args = (bits, struct.pack("!i", count))
                assert cycle(peer, [bind(args, (1,), (1,), statement), execute]) == [
                    (b"D", struct.pack("!HiIB", 1, 5, 5, packed))
                ]
            for args in ((None, struct.pack("!i", 1)), (bits, None)):
                assert cycle(peer, [bind(args, (1,), (1,), statement), execute]) == [
                    (b"D", struct.pack("!Hi", 1, -1))
                ]
            assert cycle(peer, [close]) == []
            assert peer.query(f"SELECT pg_catalog.{name}(B'11001'::varbit, 1)") == [
                ["10010" if direction == "left" else "01100"]
            ]


def verify_varbit_concatenation(peers):
    statement = b"varbit_concat"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    for peer in peers:
        rows = peer.query(
            "SELECT o.oid, o.oprleft::oid, o.oprright::oid, o.oprresult::oid, o.oprcom::oid, "
            "p.oid, p.proname, p.prosrc, p.proisstrict, p.provolatile, "
            "obj_description(o.oid, 'pg_operator'), obj_description(p.oid, 'pg_proc') "
            "FROM pg_operator o JOIN pg_proc p ON o.oprcode::oid=p.oid "
            "WHERE o.oid = to_regoperator('pg_catalog.||(varbit,varbit)')::oid "
            "AND p.oid = to_regprocedure('pg_catalog.bitcat(varbit,varbit)')::oid"
        )
        assert rows == [["1797", "1562", "1562", "1562", "0", "1679", "bitcat", "bitcat",
                         "t", "i", "concatenate", "implementation of || operator"]], rows
        for expression, expected in (
            ("B'11001' || $1", 0xCD), ("$1 || B'11001'", 0xB9),
            ("pg_catalog.bitcat(B'11001',$1)", 0xCD), ("pg_catalog.bitcat($1,B'11001')", 0xB9),
        ):
            messages = cycle(peer, [parse("SELECT " + expression, name=statement), describe],
                             parameter_description=True)
            assert messages[0] == (b"t", struct.pack("!HI", 1, 1562)), messages
            assert messages[1][0] == b"T" and messages[1][1][-12:] == struct.pack("!Ihih", 1562, -1, -1, 0)
            for payload, fmt in ((b"101", 0), (struct.pack("!IB", 3, 0xA7), 1)):
                assert cycle(peer, [bind((payload,), (fmt,), (1,), statement), execute]) == [
                    (b"D", struct.pack("!HiIB", 1, 5, 8, expected))
                ]
            assert cycle(peer, [bind((None,), (1,), (1,), statement), execute]) == [
                (b"D", struct.pack("!Hi", 1, -1))
            ]
            assert cycle(peer, [close]) == []
        assert peer.query(
            "SELECT '10101'::bit varying(3), '101'::pg_catalog.varbit(8), B'01' || B'11'"
        ) == [["101", "101", "0111"]]
        assert peer.query(
            "SELECT pg_catalog.bitcat(B'', B'01'), pg_catalog.bitcat(B'01', B''), "
            "pg_catalog.bitcat(B'', B'')"
        ) == [["01", "01", ""]]
        assert peer.query(
            "SELECT ~'101'::varbit, '101'::varbit << 1, '101'::varbit = B'101'"
        ) == [["010", "010", "t"]]
        messages = cycle(peer, [parse("SELECT $1::varbit[]", name=statement), describe],
                         parameter_description=True)
        assert messages[0] == (b"t", struct.pack("!HI", 1, 1563)), messages
        assert cycle(peer, [bind((b'{1,101,NULL}',), statement=statement), execute]) == [
            (b"D", struct.pack("!Hi", 1, 12) + b'{1,101,NULL}')
        ]
        assert cycle(peer, [close]) == []


def verify_bit_substring(peers):
    statement = b"bit_substring"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    description = b"\0\1result\0" + struct.pack("!IhIhih", 0, 0, 1560, -1, -1, 0)
    bits = struct.pack("!IB", 7, 0xCA)
    for peer in peers:
        rows = peer.query(
            "SELECT oid, prosrc, prorettype::oid, proisstrict, provolatile, obj_description(oid, 'pg_proc') "
            "FROM pg_proc WHERE oid IN ('substring(bit,int)'::regprocedure, "
            "'substring(bit,int,int)'::regprocedure) ORDER BY oid"
        )
        assert rows == [
            ["1680", "bitsubstr", "1560", "t", "i", "extract portion of bitstring"],
            ["1699", "bitsubstr_no_len", "1560", "t", "i", "extract portion of bitstring"],
        ], rows
        for expression, arity, bounds in (
            ("substring($1 FROM $2)", 2, ((2, None, 6, b"\x94"), (8, None, 0, b""))),
            ("pg_catalog.substring($1,$2,$3)", 3,
             ((2, 3, 3, b"\x80"), (0, 3, 2, b"\xc0"), (2, 2147483647, 6, b"\x94"),
              (-2147483648, 2147483647, 0, b""))),
        ):
            messages = cycle(peer, [parse(f"SELECT {expression} AS result", (1560,), name=statement),
                                    describe], parameter_description=True)
            assert messages == [
                (b"t", struct.pack("!HI", arity, 1560) + struct.pack("!I", 23) * (arity - 1)),
                (b"T", description),
            ], messages
            if arity == 3:
                args = (bits, struct.pack("!i", 1), struct.pack("!i", -1))
                assert cycle(peer, [bind(args, (1,), (1,), statement), execute], with_message=True) == [
                    (b"E", "22011", "negative substring length not allowed")
                ]
            for start, count, width, packed in bounds:
                args = (bits, struct.pack("!i", start))
                if count is not None:
                    args += (struct.pack("!i", count),)
                assert cycle(peer, [bind(args, (1,), (1,), statement), execute]) == [
                    (b"D", struct.pack("!HiI", 1, 4 + len(packed), width) + packed)
                ]
            assert cycle(peer, [bind((None,) * arity, (1,), (1,), statement), execute]) == [
                (b"D", struct.pack("!Hi", 1, -1))
            ]
            assert cycle(peer, [close]) == []
        assert peer.query("SELECT substring(B'10101'::varbit FROM 2 FOR 2), substring('abcd' FROM 2)") == [
            ["01", "bcd"]
        ]


def verify_ranking_range_offset_parameters(peers):
    statement = b"rank_range_offset"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    for peer in peers:
        for key_type, offset_type, oid, encoded in (
            ("int4", "int4", 23, struct.pack("!i", 1)),
            ("date", "interval", 1186, struct.pack("!qii", 0, 1, 0)),
        ):
            key = "x" if key_type == "int4" else "DATE '2026-01-01' + x"
            sql = (f"SELECT rank() OVER (ORDER BY {key} RANGE $1 PRECEDING) "
                   "FROM (VALUES (1), (1), (2)) AS input(x) ORDER BY 1")
            messages = cycle(peer, [parse(sql, name=statement), describe], parameter_description=True)
            assert messages[0] == (b"t", struct.pack("!HI", 1, oid)), (offset_type, messages)
            expected = [(b"D", struct.pack("!Hiq", 1, 8, rank)) for rank in (1, 1, 3)]
            for value in (encoded, None):
                result = cycle(peer, [bind((value,), (1,), (1,), statement), execute], with_message=True)
                assert result == expected, (key_type, value, result)
            assert cycle(peer, [close]) == []
        for specification, sqlstate in (
            ("RANGE 1 PRECEDING", "42P20"),
            ("ORDER BY x, x + 1 RANGE 1 PRECEDING", "42P20"),
            ("ORDER BY x RANGE x PRECEDING", "42P10"),
            ("ORDER BY x RANGE (SELECT x) PRECEDING", "42P10"),
            ("ORDER BY x RANGE count(*) PRECEDING", "42803"),
            ("ORDER BY x::text RANGE 1 PRECEDING", "0A000"),
            ("ORDER BY x RANGE INTERVAL '1 day' PRECEDING", "0A000"),
        ):
            sql = f"SELECT rank() OVER ({specification}) FROM (VALUES (1)) AS input(x)"
            assert cycle(peer, [parse(sql)]) == [(b"E", sqlstate)], specification
        peer.query("CREATE TABLE rank_range_input (k int)")
        peer.query("INSERT INTO rank_range_input VALUES (1), (1), (2)")
        peer.query("CREATE VIEW rank_range_view AS SELECT rank() OVER "
                   "(ORDER BY k RANGE 1 PRECEDING) AS r FROM rank_range_input")
        try:
            [[definition]] = peer.query("SELECT pg_get_viewdef('rank_range_view'::regclass)")
            peer.query("CREATE VIEW rank_range_copy AS " + definition)
            assert peer.query("SELECT r FROM rank_range_copy ORDER BY r") == [["1"], ["1"], ["3"]]
        finally:
            peer.query("DROP VIEW IF EXISTS rank_range_copy, rank_range_view")
            peer.query("DROP TABLE rank_range_input")


def verify_range_offset_aggregates(peers):
    source = ("FROM (VALUES (1, 1, 5), (1, 1, 7), (1, 3, 10), (1, NULL::int, 11), "
              "(1, NULL::int, 13), (2, 2, 3), (2, 4, 17)) AS v(p, k, n) ORDER BY p, n")
    queries = [
        "SELECT p, n, sum(n) OVER (PARTITION BY p ORDER BY k "
        "RANGE BETWEEN 1 PRECEDING AND 2 FOLLOWING), rank() OVER "
        "(PARTITION BY p ORDER BY k RANGE BETWEEN 1 PRECEDING AND 2 FOLLOWING) " + source,
        "SELECT p, n, sum(n) OVER (PARTITION BY p ORDER BY k DESC NULLS LAST "
        "RANGE BETWEEN CURRENT ROW AND 1 FOLLOWING), count(*) OVER "
        "(PARTITION BY p ORDER BY k DESC NULLS LAST RANGE BETWEEN CURRENT ROW AND 1 FOLLOWING) " + source,
        "SELECT p, n, sum(n) OVER (PARTITION BY p ORDER BY DATE '2024-02-27' + k "
        "RANGE BETWEEN INTERVAL '2 days' PRECEDING AND INTERVAL '1 day' PRECEDING) " + source,
        "SELECT p, n, sum(n) OVER (PARTITION BY p ORDER BY k NULLS FIRST "
        "RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) " + source,
        "SELECT p, n, count(*) OVER (PARTITION BY p ORDER BY k DESC NULLS LAST "
        "RANGE BETWEEN 1 FOLLOWING AND 2 FOLLOWING), dense_rank() OVER "
        "(PARTITION BY p ORDER BY k DESC NULLS LAST RANGE BETWEEN 1 FOLLOWING AND 2 FOLLOWING) "
        + source,
        "SELECT p, n, count(*) OVER (PARTITION BY p ORDER BY k "
        "RANGE BETWEEN UNBOUNDED PRECEDING AND 2 FOLLOWING) " + source,
        "SELECT k, sum(n) OVER w, count(n) OVER w, count(*) OVER w "
        "FROM (VALUES (1, 9223372036854775807::bigint), (2, 9223372036854775807::bigint), "
        "(3, NULL::bigint), (5, NULL::bigint), (8, '-9223372036854775808'::bigint)) AS v(k, n) "
        "WINDOW w AS (ORDER BY k RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY k",
        "SELECT p, n, sum(n) OVER w, max(n) OVER w "
        + source.removesuffix(" ORDER BY p, n")
        + " WINDOW w AS (PARTITION BY p ORDER BY k RANGE 2 PRECEDING) ORDER BY p, n",
    ]
    for sql in queries:
        results = [peer.query(sql) for peer in peers]
        assert all(result == results[0] for result in results), (sql, results)
    for peer in peers:
        statement = b"sum_range_offset"
        describe = frame(b"D", b"S" + statement + b"\0")
        execute = frame(b"E", bytes(5))
        sql = ("SELECT sum(x) OVER (ORDER BY x RANGE $1 PRECEDING) "
               "FROM (VALUES (1), (2), (4)) AS v(x) ORDER BY x")
        messages = cycle(peer, [parse(sql, name=statement), describe], parameter_description=True)
        assert messages[0] == (b"t", struct.pack("!HI", 1, 23)), messages
        for offset, sums in ((1, (1, 3, 4)), (2, (1, 3, 6))):
            assert cycle(peer, [bind((struct.pack("!i", offset),), (1,), (1,), statement), execute]) == [
                (b"D", struct.pack("!Hiq", 1, 8, value)) for value in sums
            ]
        assert cycle(peer, [frame(b"C", b"S" + statement + b"\0")]) == []
        for offset, state in (("NULL::int", "22004"), ("-1", "22013")):
            sql = (f"SELECT sum(x) OVER (ORDER BY x RANGE {offset} PRECEDING) "
                   "FROM (VALUES (1), (2)) AS v(x)")
            try:
                peer.query(sql)
            except WireError as error:
                assert error.sqlstate == state, error.fields
            else:
                raise AssertionError(sql)
    query = (
        "SELECT k, sum(k) OVER (ORDER BY k RANGE BETWEEN 3 PRECEDING AND 2 FOLLOWING) "
        "FROM generate_series(1, 2000) AS v(k) ORDER BY k"
    )
    mixed_records = (
        "SELECT id, length(payload), sum(k) OVER (ORDER BY k "
        "RANGE BETWEEN 1 PRECEDING AND 2 FOLLOWING) FROM "
        "(SELECT id, id + (id / 7) * 10 AS k, "
        f"CASE WHEN id % 9 = 0 THEN '{'x' * 5000}' ELSE 'a' END AS payload "
        "FROM generate_series(1, 300) AS input(id)) v ORDER BY id"
    )
    results = []
    reference, native = peers
    for peer in (reference, native):
        peer.query("SET work_mem = '64kB'")
        try:
            results.append((peer.query(query), peer.query(mixed_records)))
            if peer is native:
                [[document]] = peer.query(
                    "EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) "
                    "SELECT sum(k) OVER (ORDER BY 1 + 1 RANGE 1 PRECEDING) "
                    "FROM generate_series(1, 2000) AS v(k)"
                )
                assert json.loads(document)[0]["Native Peak Temp Bytes"] > 0, document
        finally:
            peer.query("RESET work_mem")
    assert tuple(map(len, results[0])) == (2000, 300)
    assert all(result == results[0] for result in results)


def verify_overlaps_endpoints(peers):
    statement = b"overlaps_endpoints"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    for peer in peers:
        rows = peer.query(
            "SELECT oid, prosrc, proisstrict FROM pg_proc WHERE oid IN "
            "(1271,1304,1308,2041) ORDER BY oid"
        )
        assert rows == [
            ["1271", "overlaps_timetz", "f"], ["1304", "overlaps_timestamp", "f"],
            ["1308", "overlaps_time", "f"], ["2041", "overlaps_timestamp", "f"],
        ], rows
        sql = "SELECT ($1,$2) OVERLAPS ROW($3,$4)"
        messages = cycle(peer, [parse(sql, (1083,) * 4, name=statement), describe],
                         parameter_description=True)
        assert messages[0] == (b"t", struct.pack("!HIIII", 4, *((1083,) * 4))), messages
        for endpoints, expected in (
            ((3, 1, 2, 4), b"\1"),
            ((1, 2, 2, 4), b"\0"),
            ((2, 2, 2, 2), b"\1"),
            ((None, 2, 1, 4), b"\1"),
            ((1, None, 2, 4), None),
            ((None, None, 2, 4), None),
            ((1, 2, 3, None), None),
            ((1, 3, 1, None), None),
        ):
            arguments = tuple(None if n is None else struct.pack("!q", n) for n in endpoints)
            field = struct.pack("!Hi", 1, -1 if expected is None else 1)
            assert cycle(peer, [bind(arguments, (1,), (1,), statement), execute]) == [
                (b"D", field + (expected or b""))
            ], endpoints
        assert cycle(peer, [close]) == []
        assert peer.query(
            "SELECT ('10:00+02'::timetz, '11:00+02'::timetz) "
            "OVERLAPS ('08:30+00'::timetz, '09:30+00'::timetz) IS TRUE, "
            "(TIMESTAMP '2026-01-02', TIMESTAMP '2026-01-03') "
            "OVERLAPS (TIMESTAMP '2026-01-03', TIMESTAMP '2026-01-04'), "
            "(TIMESTAMPTZ '2026-01-02 00:00+00', TIMESTAMPTZ 'infinity') "
            "OVERLAPS (TIMESTAMPTZ '2026-01-03 00:00+00', TIMESTAMPTZ '2026-01-04 00:00+00')"
        ) == [["t", "f", "t"]]


def verify_overlaps_durations(peers):
    statement = b"overlaps_durations"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    catalog_rows = []
    for peer in peers:
        catalog_rows.append(peer.query(
            "SELECT oid, prosrc, proisstrict, provolatile, proparallel, procost, "
            "obj_description(oid, 'pg_proc'), pg_get_functiondef(oid) FROM pg_proc "
            "WHERE oid IN (1305,1306,1307,1309,1310,1311,2042,2043,2044) ORDER BY oid"
        ))
        messages = cycle(peer, [parse("SELECT ($1,$2) OVERLAPS ($3,$4)",
                                      (1083, 1186, 1083, 1186), name=statement), describe],
                         parameter_description=True)
        assert messages[0] == (b"t", struct.pack("!HIIII", 4, 1083, 1186, 1083, 1186)), messages
        duration = struct.pack("!qii", 2, 0, 0)
        for start, expected in ((2, b"\1"), (3, b"\0"), (None, None)):
            args = (struct.pack("!q", 1), duration,
                    None if start is None else struct.pack("!q", start), duration)
            field = struct.pack("!Hi", 1, -1 if expected is None else 1)
            assert cycle(peer, [bind(args, (1,), (1,), statement), execute]) == [
                (b"D", field + (expected or b""))
            ], start
        hour = 3_600_000_000
        args = (struct.pack("!q", hour), struct.pack("!qii", 2**63 - 1, 0, 0),
                struct.pack("!q", 10 * hour), struct.pack("!qii", hour, 0, 0))
        assert cycle(peer, [bind(args, (1,), (1,), statement), execute]) == [
            (b"D", struct.pack("!HiB", 1, 1, 1))
        ]
        assert cycle(peer, [close]) == []
        assert peer.query(
            "SELECT (TIME '23:00', INTERVAL '2 hours') OVERLAPS (TIME '02:00', TIME '03:00'), "
            "(TIMESTAMP '2024-01-31', INTERVAL '1 month') "
            "OVERLAPS (TIMESTAMP '2024-02-28', TIMESTAMP '2024-03-01'), "
            "(TIMESTAMP '2024-02-28', TIMESTAMP '2024-03-01') "
            "OVERLAPS (TIMESTAMP '2024-02-29', INTERVAL '-1 month'), "
            "(TIME '02:00', NULL::interval) OVERLAPS (TIME '01:00', TIME '03:00'), "
            "(DATE '2026-01-01', DATE '2026-01-03') OVERLAPS (DATE '2026-01-02', DATE '2026-01-04'), "
            "(CASE WHEN (TIME '01:00', TIME '03:00') OVERLAPS (TIME '02:00', TIME '04:00') "
            "THEN TIME '01:00' ELSE TIME '05:00' END, TIME '03:00') "
            "OVERLAPS (TIME '02:00', TIME '04:00')"
        ) == [["t", "t", "t", "t", "t", "t"]]
        dst = ("SELECT (TIMESTAMPTZ '2026-03-07 17:00+00', INTERVAL '1 day') "
               "OVERLAPS (TIMESTAMPTZ '2026-03-08 16:30+00', TIMESTAMPTZ '2026-03-08 17:30+00')")
        try:
            peer.query("SET TIME ZONE 'America/New_York'")
            assert peer.query(dst) == [["f"]]
            peer.query("SET TIME ZONE 'UTC'")
            assert peer.query(dst) == [["t"]]
        finally:
            peer.query("RESET TIME ZONE")
        for sql, message, position in (
            ("SELECT ROW(1) OVERLAPS (1, 2)",
             "wrong number of parameters on left side of OVERLAPS expression", "8"),
            ("SELECT (1, 2) OVERLAPS ROW(1, 2, 3)",
             "wrong number of parameters on right side of OVERLAPS expression", "24"),
            ("SELECT 1 oVeRlApS (1,2)", 'syntax error at or near "oVeRlApS"', "10"),
            ("SELECT (1,2) OVERLAPS 1", 'syntax error at or near "1"', "23"),
            ("SELECT (1,2) OVERLAPS", "syntax error at end of input", "22"),
            ("SELECT ((1,2)) OVERLAPS (1,2)", 'syntax error at or near "OVERLAPS"', "16"),
            ("SELECT (1,2) OVERLAPS ((1,2))", 'syntax error at or near ")"', "29"),
        ):
            try:
                peer.query(sql)
            except WireError as error:
                assert error.sqlstate == "42601", error.fields
                assert error.fields["P"] == position, error.fields
                assert error.fields["M"] == message, error.fields
            else:
                raise AssertionError(sql)
    assert all(len(rows) == 9 for rows in catalog_rows), catalog_rows
    assert all(rows == catalog_rows[0] for rows in catalog_rows), catalog_rows


def verify_bit_position_and_overlay(peers):
    statement = b"bit_position_overlay"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    bits = struct.pack("!IB", 7, 0xCA)
    empty = struct.pack("!I", 0)
    for peer in peers:
        rows = peer.query(
            "SELECT oid, prosrc, prorettype::oid, obj_description(oid, 'pg_proc') FROM pg_proc "
            "WHERE oid IN ('position(bit,bit)'::regprocedure, 'overlay(bit,bit,int)'::regprocedure, "
            "'overlay(bit,bit,int,int)'::regprocedure) ORDER BY oid"
        )
        assert rows == [
            ["1698", "bitposition", "23", "position of sub-bitstring"],
            ["3030", "bitoverlay", "1560", "substitute portion of bitstring"],
            ["3031", "bitoverlay_no_len", "1560", "substitute portion of bitstring"],
        ], rows
        messages = cycle(peer, [parse("SELECT position($2 IN $1)", (1560,), name=statement),
                                describe], parameter_description=True)
        assert messages[0] == (b"t", struct.pack("!HII", 2, 1560, 1560)), messages
        for source, needle, expected in (
            (bits, struct.pack("!IB", 3, 0x20), 3),
            (bits, struct.pack("!IB", 3, 0xE0), 0),
            (bits, empty, 1),
            (empty, empty, 0),
        ):
            assert cycle(peer, [bind((source, needle), (1,), (1,), statement), execute]) == [
                (b"D", struct.pack("!Hii", 1, 4, expected))
            ]
        assert cycle(peer, [bind((bits, None), (1,), (1,), statement), execute]) == [
            (b"D", struct.pack("!Hi", 1, -1))
        ]
        assert cycle(peer, [close]) == []
        assert peer.query("SELECT pg_catalog.position(B'1100101'::varbit, B'001')") == [["3"]]

        messages = cycle(peer, [parse("SELECT overlay($1 PLACING $2 FROM $3 FOR $4)",
                                      (1560,), name=statement), describe], parameter_description=True)
        assert messages[0] == (b"t", struct.pack("!HIIII", 4, 1560, 1560, 23, 23)), messages
        assert messages[1][0] == b"T" and messages[1][1][-12:] == struct.pack("!Ihih", 1560, -1, -1, 0)
        replacement = struct.pack("!IB", 2, 0xC0)
        for start, count, state, message in (
            (0, 1, "22011", "negative substring length not allowed"),
            (2147483647, 1, "22003", "integer out of range"),
        ):
            args = (bits, replacement, struct.pack("!i", start), struct.pack("!i", count))
            assert cycle(peer, [bind(args, (1,), (1,), statement), execute], with_message=True) == [
                (b"E", state, message)
            ]
        for start, count, width, packed in ((2, 3, 6, b"\xf4"), (2, -1, 10, b"\xf9\x40"),
                                             (10, 1, 9, b"\xcb\x80")):
            args = (bits, replacement, struct.pack("!i", start), struct.pack("!i", count))
            assert cycle(peer, [bind(args, (1,), (1,), statement), execute]) == [
                (b"D", struct.pack("!HiI", 1, 4 + len(packed), width) + packed)
            ]
        assert cycle(peer, [close]) == []
        assert peer.query("SELECT overlay(B'1100101'::varbit PLACING B'11' FROM 2)") == [["1110101"]]


def verify_catalog_string_binary_formats(peers):
    execute = frame(b'E', bytes(5))
    for oid, payloads in ((18, (b'\0', b'A', b'\x80', b'\xff')),
                          (19, (b'', b'a' * 63, ('é' * 31 + 'x').encode()))):
        for payload in (*payloads, None):
            row = struct.pack('!Hi', 1, -1 if payload is None else len(payload)) + (payload or b'')
            frames = [parse('SELECT $1', (oid,)), bind((payload,), (1,), (1,)), execute]
            for peer in peers:
                assert cycle(peer, frames, with_message=True) == [(b'D', row)], (oid, payload)
    for oid, payload, state in (
        (18, b'', '08P01'), (18, b'ab', '22P03'),
        (19, ('é' * 32).encode(), '42622'), (19, b'\xff', '22021'), (19, b'a\0b', '22021'),
    ):
        frames = [parse('SELECT $1', (oid,)), bind((payload,), (1,), (1,)), execute]
        for peer in peers:
            assert cycle(peer, frames) == [(b'E', state)], (oid, payload, state)


def verify_array_binary_formats(peers):
    execute = frame(b'E', bytes(5))

    def pack_array(element_oid, shape, fields):
        return (
            struct.pack('!iiI', len(shape), int(None in fields), element_oid)
            + b''.join(struct.pack('!ii', length, bound) for length, bound in shape)
            + b''.join(struct.pack('!i', -1 if field is None else len(field)) + (field or b'')
                       for field in fields)
        )

    vector_payload = pack_array(21, ((2, 0),), (struct.pack('!h', -32768), struct.pack('!h', 32767)))
    for oid, payload in (
        (1007, pack_array(23, ((2, -2), (2, 4)), (struct.pack('!i', 1), None,
                                                  struct.pack('!i', -3), struct.pack('!i', 4)))),
        (1009, pack_array(25, ((2, 0),), ('é'.encode(), b''))),
        (1185, pack_array(1184, ((1, 1),), (struct.pack('!q', 42),))),
        (1007, pack_array(23, (), ())),
        (22, vector_payload),
        (1006, pack_array(22, ((2, 1),), (vector_payload, None))),
        (1563, pack_array(1562, ((2, -2), (2, 4)), (struct.pack('!IB', 3, 0xA0), None,
                                                     struct.pack('!I', 0), struct.pack('!IB', 5, 0x88)))),
        (1563, pack_array(1562, (), ())),
    ):
        frames = [parse('SELECT $1', (oid,)), bind((payload,), (1,), (1,)), execute]
        for peer in peers:
            assert cycle(peer, frames, with_message=True) == [
                (b'D', struct.pack('!Hi', 1, len(payload)) + payload)
            ], (oid, payload)
    for payload, state in (
        (pack_array(25, (), ()), '42804'),
        (struct.pack('!i', 7), '54000'),
        (pack_array(23, ((1, 2147483647),), (None,)), '54000'),
        (pack_array(23, ((1, 1),), (b'\0',)), '08P01'),
        (pack_array(23, (), ()) + b'\0', '22P03'),
    ):
        frames = [parse('SELECT $1', (1007,)), bind((payload,), (1,)), execute]
        for peer in peers:
            assert cycle(peer, frames) == [(b'E', state)], (payload, state)
    for payload in (pack_array(21, (), ()),
                    pack_array(21, ((1, 1),), (struct.pack('!h', 1),)),
                    pack_array(21, ((1, 0),), (None,))):
        for peer in peers:
            response = cycle(peer, [parse('SELECT $1', (22,)), bind((payload,), (1,)), execute],
                             with_message=True)
            assert response == [(b'E', '22P03', 'invalid int2vector data')], response
    catalog_sql = (
        "SELECT i.indkey FROM pg_catalog.pg_index i "
        "JOIN pg_catalog.pg_class c ON i.indrelid = c.oid "
        "WHERE c.relname = 'wire_int2vector'"
    )
    for peer in peers:
        peer.query('CREATE TABLE wire_int2vector (id int PRIMARY KEY)')
        try:
            for sql, payload in (
                ("SELECT ''::int2vector", pack_array(21, ((0, 0),), ())),
                (catalog_sql, pack_array(21, ((1, 0),), (struct.pack('!h', 1),))),
            ):
                response = cycle(peer, [parse(sql), bind(results=(1,)), execute], with_message=True)
                assert response == [(b'D', struct.pack('!Hi', 1, len(payload)) + payload)], response
        finally:
            peer.query('DROP TABLE wire_int2vector')

    oid_payload = pack_array(26, ((3, 0),), tuple(struct.pack('!I', n) for n in (23, 26, 0xffffffff)))
    for peer in peers:
        for frames in (
            [parse('SELECT $1', (30,)), bind((oid_payload,), (1,), (1,)), execute],
            [parse('SELECT $1', (30,)), bind((b'23 0x1a -1',), results=(1,)), execute],
        ):
            response = cycle(peer, frames)
            assert response == [(b'D', struct.pack('!Hi', 1, len(oid_payload)) + oid_payload)], response
        for payload in (pack_array(26, (), ()),
                        pack_array(26, ((1, 1),), (struct.pack('!I', 23),)),
                        pack_array(26, ((1, 0),), (None,))):
            response = cycle(peer, [parse('SELECT $1', (30,)), bind((payload,), (1,)), execute],
                             with_message=True)
            assert response == [(b'E', '22P03', 'invalid oidvector data')], response
        empty_payload = pack_array(26, ((0, 0),), ())
        response = cycle(peer, [parse("SELECT ''::oidvector"), bind(results=(1,)), execute])
        assert response == [(b'D', struct.pack('!Hi', 1, len(empty_payload)) + empty_payload)], response


def verify_dml_parameter_inference(peers):
    execute = frame(b'E', b'\0' + struct.pack('!I', 0))
    describe = frame(b'D', b'S\0')
    for peer in peers:
        peer.query('CREATE TABLE bind_assignment (id integer PRIMARY KEY, label text)')
        cases = (
            ('INSERT INTO bind_assignment VALUES ($1, $2) RETURNING label', (21,),
             (b'\0\1', b'insert'), (1, 0), (21, 25)),
            ('UPDATE bind_assignment SET label = $1 RETURNING label', (),
             (b'update',), (), (25,)),
            ('INSERT INTO bind_assignment VALUES (1, $1) ON CONFLICT (id) '
             'DO UPDATE SET label = $2 RETURNING label', (0, 0), (b'other', b'upsert'), (), (25, 25)),
        )
        for sql, supplied, values, formats, resolved in cases:
            response = cycle(peer, [parse(sql, supplied), describe, bind(values, formats), execute], with_message=True,
                             parameter_description=True)
            metadata = struct.pack('!H' + 'I' * len(resolved), len(resolved), *resolved)
            assert (b't', metadata) in response, (sql, response)
            value = values[-1]
            assert (b'D', struct.pack('!Hi', 1, len(value)) + value) in response, (sql, response)
        peer.query('ALTER TABLE bind_assignment ADD COLUMN samples bigint[]')
        peer.query('UPDATE bind_assignment SET samples = ARRAY[1, 2, 3]::bigint[]')
        for sql, values, resolved, expected in (
            ('UPDATE bind_assignment SET samples[$1] = $2 RETURNING samples[$1]',
             (b'2', b'4294967296'), (23, 20), b'4294967296'),
            ('UPDATE bind_assignment SET samples[$1] = $1::bigint RETURNING samples[2]',
             (b'2',), (20,), b'2'),
            ('UPDATE bind_assignment SET samples[$1:$2] = $3 RETURNING samples[$1:$2]',
             (b'2', b'3', b'{4294967297,4294967298}'), (23, 23, 1016), b'{4294967297,4294967298}'),
            ('UPDATE bind_assignment SET label = $1 WHERE $2 RETURNING label',
             (b'where', b'true'), (25, 16), b'where'),
            ('UPDATE bind_assignment SET id = $1 RETURNING $1::bigint',
             (b'1',), (20,), b'1'),
            ('UPDATE bind_assignment SET label = label RETURNING $1',
             (b'projection',), (25,), b'projection'),
            ('INSERT INTO bind_assignment (id, label) SELECT $1, $2 WHERE $3 RETURNING label',
             (b'1', b'insert select', b'false'), (23, 25, 16), None),
            ('INSERT INTO bind_assignment (id, label) SELECT $1, $2 WHERE $3 '
             'ON CONFLICT (id) DO UPDATE SET label = excluded.label RETURNING label',
             (b'1', b'insert select', b'true'), (23, 25, 16), b'insert select'),
            ('INSERT INTO bind_assignment VALUES (1, $1) ON CONFLICT (id) '
             'DO UPDATE SET label = excluded.label WHERE $2 RETURNING label',
             (b'conflict', b'true'), (25, 16), b'conflict'),
            ('DELETE FROM bind_assignment WHERE $1 RETURNING label', (None,), (16,), None),
            ('DELETE FROM bind_assignment WHERE $1 RETURNING label', (b'true',), (16,), b'conflict'),
        ):
            response = cycle(peer, [parse(sql), describe, bind(values), execute], with_message=True,
                             parameter_description=True)
            metadata = struct.pack('!H' + 'I' * len(resolved), len(resolved), *resolved)
            assert (b't', metadata) in response, (sql, response)
            if expected is None:
                assert all(tag != b'D' for tag, _ in response), (sql, response)
            else:
                assert (b'D', struct.pack('!Hi', 1, len(expected)) + expected) in response, (sql, response)
        peer.query('ALTER TABLE bind_assignment ADD COLUMN enabled boolean, ADD COLUMN amount bigint')
        sql = 'INSERT INTO bind_assignment (id, enabled) SELECT 1, $1 WHERE $1 RETURNING enabled'
        response = cycle(peer, [parse(sql), describe, bind((b'true',)), execute], parameter_description=True)
        assert (b't', struct.pack('!HI', 1, 16)) in response, response
        assert (b'D', struct.pack('!Hi1s', 1, 1, b't')) in response, response
        for sql in (
            'INSERT INTO bind_assignment (id) SELECT $1 WHERE $1',
            'INSERT INTO bind_assignment (id, amount) SELECT $1, $1',
            'INSERT INTO bind_assignment (id, amount) VALUES ($1, $1)',
            'INSERT INTO bind_assignment (id, amount) VALUES ($1, $1::bigint)',
            'UPDATE bind_assignment SET id = $1, amount = $1',
            'UPDATE bind_assignment SET id = $1, amount = $1::bigint',
            'UPDATE bind_assignment SET samples[$1] = $1',
            'UPDATE bind_assignment SET samples[$1:2] = $1',
            'INSERT INTO bind_assignment (id) VALUES (1) ON CONFLICT (id) '
            'DO UPDATE SET id = $1, amount = $1',
        ):
            assert cycle(peer, [parse(sql)]) == [(b'E', '42P08')], sql
        peer.query('DROP TABLE bind_assignment')


def verify_row_assignment_parameter_inference(peers):
    execute = frame(b"E", bytes(5))
    describe = frame(b"D", b"S\0")
    for peer in peers:
        peer.query(
            "CREATE TABLE wire_row_set(id int PRIMARY KEY, a int DEFAULT 7, b varchar(3) DEFAULT 'abc')"
        )
        try:
            peer.query("INSERT INTO wire_row_set VALUES (1, 2, 'old')")
            sql = "UPDATE wire_row_set SET (a,b)=ROW($1,$2) WHERE id=$3 RETURNING a,b"
            metadata = cycle(peer, [parse(sql), describe], with_message=True,
                             parameter_description=True)
            assert len(metadata) == 2 and metadata[0] == (
                b"t", struct.pack("!HIII", 3, 23, 1043, 23)
            ) and metadata[1][0] == b"T", metadata
            for value, label in ((8, b"one"), (9, b"two")):
                response = cycle(peer, [
                    bind((struct.pack("!i", value), label, struct.pack("!i", 1)),
                         formats=(1, 0, 1), results=(1, 0)),
                    execute,
                ], with_message=True)
                assert response == [
                    (b"D", struct.pack("!Hiii", 2, 4, value, len(label)) + label),
                ], response
            assert peer.query(
                "UPDATE wire_row_set SET (a,b)=(a+1,DEFAULT), id=id RETURNING a,b"
            ) == [["10", "abc"]]
            assert peer.query(
                "UPDATE wire_row_set SET (id,a)=(a,id) RETURNING id,a"
            ) == [["10", "1"]]
            upsert = (
                "INSERT INTO wire_row_set VALUES (10,12,'new') ON CONFLICT(id) "
                "DO UPDATE SET (a,b)=(excluded.a,$1) RETURNING a,b"
            )
            response = cycle(peer, [parse(upsert), describe, bind((b"up",)), execute],
                             with_message=True, parameter_description=True)
            assert len(response) == 3 and response[0] == (
                b"t", struct.pack("!HI", 1, 1043)
            ) and response[1][0] == b"T" and response[2] == (
                b"D", struct.pack("!Hi2si2s", 2, 2, b"12", 2, b"up")
            ), response
            for bad, state in (
                ("UPDATE wire_row_set SET (a,b)=ROW(1)", "42601"),
                ("UPDATE wire_row_set SET (a,b)=($1,$1)", "42P08"),
                ("UPDATE wire_row_set SET (a,a)=(1,2)", "42601"),
            ):
                assert cycle(peer, [parse(bad)]) == [(b"E", state)], bad
            for value in ("1", "EXISTS (SELECT 1)"):
                bad = f"UPDATE wire_row_set SET (a,b)={value}"
                assert cycle(peer, [parse(bad)], with_message=True) == [
                    (b"E", "0A000", "source for a multiple-column UPDATE item must be a sub-SELECT or ROW() expression"),
                ], bad
            for prefix in (
                "UPDATE wire_row_set SET",
                "UPDATE wire_row_set AS alias SET",
                "INSERT INTO wire_row_set VALUES (10,12,'new') ON CONFLICT(id) DO UPDATE SET",
            ):
                for assignment, state, message in (
                    ("missing.a=1", "42703",
                     'column "missing" of relation "wire_row_set" does not exist'),
                    ("(wire_row_set.a,id)=ROW(1,2)", "42703",
                     'column "wire_row_set" of relation "wire_row_set" does not exist'),
                    ("a.field=1", "42804",
                     'cannot assign to field "field" of column "a" because its type integer is not a composite type'),
                    ("a.field=DEFAULT", "0A000", "cannot set a subfield to DEFAULT"),
                ):
                    assert cycle(peer, [parse(f"{prefix} {assignment}")], with_message=True) == [
                        (b"E", state, message)
                    ], (prefix, assignment)
            for assignment, hint in (
                ("alias.a=1", "SET target columns cannot be qualified with the relation name."),
                ("wire_row_set.a=1", None),
            ):
                try:
                    peer.query(f"UPDATE wire_row_set AS alias SET {assignment}")
                except WireError as error:
                    assert error.sqlstate == "42703" and error.fields.get("H") == hint
                else:
                    raise AssertionError(assignment)
            assert peer.query("SELECT id,a,b FROM wire_row_set") == [["10", "12", "up"]]
            assert peer.query(
                "INSERT INTO wire_row_set VALUES (10,14,'src') ON CONFLICT(id) "
                "DO UPDATE SET (id,a,b)=ROW(excluded.*) RETURNING a,b"
            ) == [["14", "src"]]
            star = (
                "UPDATE wire_row_set SET (a,b,id)=ROW(src.*,$1) "
                "FROM (VALUES (27,'dup')) AS src(x,x) RETURNING id,a,b"
            )
            response = cycle(peer, [parse(star), describe, bind((b"11",)), execute],
                             with_message=True, parameter_description=True)
            assert len(response) == 3 and response[0] == (
                b"t", struct.pack("!HI", 1, 23)
            ) and response[1][0] == b"T" and response[2] == (
                b"D", struct.pack("!Hi2si2si3s", 3, 2, b"11", 2, b"27", 3, b"dup")
            ), response
            assert peer.query(
                "UPDATE wire_row_set SET (a,id,b)=ROW(src.*,DEFAULT) "
                "FROM (VALUES (31,12)) AS src(x,y) RETURNING id,a,b"
            ) == [["12", "31", "abc"]]
            for bad, state in (
                ("UPDATE wire_row_set SET (a)=ROW(src.*) FROM (VALUES (1,2)) AS src(x,y)", "42601"),
                ("UPDATE wire_row_set SET (a,b)=ROW(missing.*)", "42P01"),
            ):
                assert cycle(peer, [parse(bad)]) == [(b"E", state)], bad
            assert peer.query("UPDATE wire_row_set SET (a)=ROW(21) RETURNING a") == [["21"]]
            subquery = (
                "UPDATE wire_row_set AS t SET (a,b)=(SELECT t.a+$1,$2) RETURNING a,b"
            )
            response = cycle(peer, [parse(subquery), describe,
                                    bind((struct.pack("!i", 2), b"sub"), formats=(1, 0)),
                                    execute],
                             with_message=True, parameter_description=True)
            assert len(response) == 3 and response[0] == (
                b"t", struct.pack("!HII", 2, 23, 25)
            ) and response[1][0] == b"T" and response[2] == (
                b"D", struct.pack("!Hi2si3s", 2, 2, b"23", 3, b"sub")
            ), response
            for bad, state in (
                ("UPDATE wire_row_set SET (a,b)=(SELECT 1)", "42601"),
                ("UPDATE wire_row_set SET (a)=(SELECT 1,2)", "42601"),
                ("UPDATE wire_row_set SET (a,b)=(SELECT $1,'x')", "42804"),
            ):
                assert cycle(peer, [parse(bad)]) == [(b"E", state)], bad
            ordered = (
                "UPDATE wire_row_set SET id=id+$1::int, (a,b)=(SELECT $1,$2) RETURNING id,a,b"
            )
            response = cycle(peer, [parse(ordered), describe, bind((b"2", b"ord")), execute],
                             with_message=True, parameter_description=True)
            assert len(response) == 3 and response[0] == (
                b"t", struct.pack("!HII", 2, 23, 25)
            ) and response[1][0] == b"T" and response[2] == (
                b"D", struct.pack("!Hi2si1si3s", 3, 2, b"14", 1, b"2", 3, b"ord")
            ), response
            peer.query("ALTER TABLE wire_row_set ADD COLUMN items int[] DEFAULT ARRAY[1,2]")
            assert peer.query(
                "UPDATE wire_row_set SET (items[2],b)=(3,'arr') RETURNING items,b"
            ) == [["{1,3}", "arr"]]
            peer.query("CREATE SEQUENCE wire_row_set_seq")
            assert peer.query(
                "UPDATE wire_row_set SET (a,id)=(nextval('wire_row_set_seq'),nextval('wire_row_set_seq')) "
                "RETURNING id,a"
            ) == [["1", "2"]]
        finally:
            peer.query("DROP SEQUENCE IF EXISTS wire_row_set_seq")
            peer.query("DROP TABLE wire_row_set")


def verify_prepared_literal_coercion(peers):
    execute = frame(b'E', b'\0' + struct.pack('!I', 0))
    sql = ("SELECT '01/02/2003'::date = DATE '2003-01-02', "
           "DATE '2003-01-02' = '01/02/2003', 'ordinary text'")
    for peer in peers:
        peer.query('CREATE TABLE bind_literals (d date)')
        peer.query("SET DateStyle TO 'ISO, MDY'")
        assert cycle(peer, [parse(sql, name=b'literal_mdy')]) == []
        insert = "INSERT INTO bind_literals VALUES ('01/02/2003') RETURNING d = DATE '2003-01-02'"
        assert cycle(peer, [parse(insert, name=b'literal_insert')]) == []
        peer.query("SET DateStyle TO 'ISO, DMY'")
        assert cycle(peer, [parse(sql, name=b'literal_dmy')]) == []
        for name, expected in ((b'literal_mdy', b't'), (b'literal_dmy', b'f'), (b'literal_mdy', b't')):
            text = b'ordinary text'
            row = struct.pack('!Hi1si1si', 3, 1, expected, 1, expected, len(text)) + text
            response = cycle(peer, [bind(statement=name), execute], with_message=True)
            assert response == [(b'D', row)], (name, response)
        assert cycle(peer, [bind(statement=b'literal_insert'), execute], with_message=True) == [
            (b'D', struct.pack('!Hi1s', 1, 1, b't'))]
        peer.query('RESET DateStyle')
        peer.query('DROP TABLE bind_literals')


def verify_prepared_literal_reanalysis(peers):
    execute = frame(b'E', b'\0' + struct.pack('!I', 0))
    name = b'literal_reanalysis'
    sql = "SELECT '01/02/2003'::date = DATE '2003-01-02' FROM reanalyze_literals"
    for peer in peers:
        peer.query('CREATE TABLE reanalyze_literals (id integer)')
        peer.query('INSERT INTO reanalyze_literals VALUES (1)')
        try:
            peer.query("SET DateStyle TO 'ISO, MDY'")
            assert cycle(peer, [parse(sql, name=name)]) == []
            peer.query("SET DateStyle TO 'ISO, DMY'")
            for ddl, expected in ((None, b't'),
                                  ('ALTER TABLE reanalyze_literals ADD COLUMN label text', b'f')):
                if ddl:
                    peer.query(ddl)
                response = cycle(peer, [bind(statement=name), execute], with_message=True)
                assert response == [(b'D', struct.pack('!Hi1s', 1, 1, expected))], (ddl, response)
        finally:
            peer.query('RESET DateStyle')
            peer.query('DROP TABLE reanalyze_literals')


def verify_prepared_regclass_reanalysis(peers):
    execute = frame(b'E', bytes(5))
    for peer in peers:
        peer.query('CREATE TABLE reanalyze_regclass (id integer)')
        peer.query('INSERT INTO reanalyze_regclass VALUES (1)')
        literal = "SELECT 'reanalyze_regclass'::regclass::oid"
        statements = ((b'regclass_replacement', literal + ", id FROM reanalyze_regclass"),
                      (b'regclass_literal_only', literal))
        initial = {}
        for name, sql in statements:
            assert cycle(peer, [parse(sql, name=name)]) == []
            initial[name] = cycle(peer, [bind(statement=name), execute])
        peer.query('DROP TABLE reanalyze_regclass')
        peer.query('CREATE TABLE reanalyze_regclass (id integer)')
        try:
            peer.query('INSERT INTO reanalyze_regclass VALUES (1)')
            for name, sql in statements:
                rebound = cycle(peer, [bind(statement=name), execute])
                assert rebound == cycle(peer, [parse(sql), bind(), execute]), name
                assert rebound != initial[name], name
        finally:
            peer.query('DROP TABLE reanalyze_regclass')

        peer.query('CREATE TABLE pg_class (id integer)')
        try:
            peer.query('SET search_path TO pg_catalog, public')
            name = b'regclass_search_path'
            sql = "SELECT 'pg_class'::regclass::oid"
            assert cycle(peer, [parse(sql, name=name)]) == []
            initial = cycle(peer, [bind(statement=name), execute])
            peer.query('SET search_path TO public, pg_catalog')
            rebound = cycle(peer, [bind(statement=name), execute])
            qualified = "SELECT 'public.pg_class'::regclass::oid"
            assert rebound == cycle(peer, [parse(qualified), bind(), execute])
            assert rebound != initial
        finally:
            peer.query('SET search_path TO public, pg_catalog')
            peer.query('DROP TABLE pg_class')
            peer.query('RESET search_path')


def verify_simple_case(peers):
    for peer in peers:
        peer.query('CREATE SEQUENCE case_counter')
        assert peer.query(
            "SELECT CASE nextval('case_counter') WHEN 0 THEN 0 WHEN 1 THEN "
            "CASE 2 WHEN 2 THEN 42 ELSE 3 END ELSE nextval('case_counter') END"
        ) == [['42']]
        assert peer.query("SELECT currval('case_counter'), CASE NULL WHEN NULL THEN 'bad' ELSE 'ok' END") == [
            ['1', 'ok']]
        peer.query('DROP SEQUENCE case_counter')


def verify_escape_strings(peers):
    sql = r"SELECT E'a\nb\t\v', e'\101\x42', E'\xc4\x85', E'\u0105\U0001F642', E'\uD83D\uDE42', E'it\'s'' fine', '\n'"
    for peer in peers:
        assert peer.query(sql) == [["a\nb\t\v", "AB", "ą", "ą🙂", "🙂", "it's' fine", r"\n"]]
        for literal, sqlstate in ((r"E'\xff'", '22021'), (r"E'\000'", '22021'),
                                  (r"E'\u123'", '22025'), (r"E'\uD800'", '42601')):
            assert cycle(peer, [parse('SELECT ' + literal)]) == [(b'E', sqlstate)], literal


def verify_database_catalog(peers):
    for peer in peers:
        assert peer.query(
            "SELECT datname, pg_get_userbyid(datdba), pg_encoding_to_char(encoding) "
            "FROM pg_catalog.pg_database WHERE datname = 'postgres'"
        ) == [['postgres', 'postgres', 'UTF8']]
        description = b"default administrative connection database"
        statement = parse(
            "SELECT s.classoid, s.description, shobj_description(d.oid, 'pg_database'), "
            "shobj_description(d.oid, 'pg_tablespace') "
            "FROM pg_catalog.pg_database d JOIN pg_catalog.pg_shdescription s ON s.objoid = d.oid "
            "WHERE d.datname = 'postgres' AND s.classoid = 1262::oid"
        )
        field = struct.pack("!i", len(description)) + description
        rows = cycle(peer, [statement, bind(results=(1,)), frame(b"E", bytes(5))])
        assert rows == [
            (b"D", struct.pack("!Hii", 4, 4, 1262) + field * 2 + struct.pack("!i", -1))
        ], rows
        assert peer.query("SELECT pg_get_userbyid(54321::oid), pg_encoding_to_char(-1)") == [
            ['unknown (OID=54321)', '']]


def verify_qualified_operators(peers):
    for peer in peers:
        assert peer.query(
            "SELECT 2 OPERATOR(pg_catalog.*) 3 + 4, 2 * 3 + 4, "
            "'a' COLLATE pg_catalog.default OPERATOR(pg_catalog.<) 'b', "
            "OPERATOR(pg_catalog.-) 4"
        ) == [['14', '10', 't', '-4']]
        assert peer.query('SELECT operator FROM (VALUES (42)) AS t(operator)') == [['42']]
        assert peer.query(
            "SELECT btboolcmp(false,true), btboolcmp(true,false), btboolcmp(true,true), "
            "btboolcmp(NULL,true) IS NULL, boollt(false,true), boolne(true,true), booleq(true,true)"
        ) == [['-1', '1', '0', 't', 't', 'f', 't']]
        assert peer.query(
            r"SELECT byteacmp('\x00'::bytea,'\x0001'::bytea), "
            r"byteacmp('\xff'::bytea,'\x00'::bytea) > 0, "
            r"byteacmp(NULL,'\x'::bytea) IS NULL, "
            r"byteaeq('\x00'::bytea,'\x00'::bytea), "
            r"bytealt('\x00'::bytea,'\xff'::bytea)"
        ) == [['-1', 't', 't', 't', 't']]
        statement = b"wire_bytea_cmp"
        messages = cycle(peer, [
            parse("SELECT byteacmp($1,$2)", (0,), name=statement),
            frame(b'D', b'S' + statement + b'\0'),
        ], parameter_description=True)
        assert messages[0] == (b't', struct.pack("!HII", 2, 17, 17)), messages
        execute = frame(b'E', bytes(5))
        for values, formats, results, expected in (
            ((br"\x00", br"\x0001"), (), (), struct.pack("!Hi2s", 1, 2, b"-1")),
            ((b"\x00", b"\x00"), (1,), (1,), struct.pack("!Hii", 1, 4, 0)),
            ((b"\x00\x01", b"\x00\xff"), (1,), (1,), None),
            ((b"", None), (1,), (1,), struct.pack("!Hi", 1, -1)),
        ):
            messages = cycle(peer, [bind(values, formats, results, statement), execute])
            if expected is None:
                # PostgreSQL returns memcmp's result, whose sign is portable.
                [(kind, data)] = messages
                width, size, comparison = struct.unpack("!Hii", data)
                assert (kind, width, size) == (b"D", 1, 4) and comparison < 0, messages
            else:
                assert messages == [(b'D', expected)], messages
        assert cycle(peer, [frame(b'C', b'S' + statement + b'\0')]) == []
        assert peer.query(
            "SELECT btoidcmp('4294967295'::oid,'0'::oid), "
            "btoidcmp('2147483647'::oid,'2147483648'::oid), "
            "btoidcmp('4294967295'::oid,'4294967295'::oid), "
            "btoidcmp(NULL,'0'::oid) IS NULL, "
            "oidlt('0'::oid,'4294967295'::oid)"
        ) == [['1', '-1', '0', 't', 't']]
        low = "'7fffffff-0000-0000-0000-000000000000'::uuid"
        high = "'80000000-0000-0000-0000-000000000000'::uuid"
        last = "'80000000-0000-0000-0000-000000000001'::uuid"
        assert peer.query(
            f"SELECT uuid_cmp({low},{high}) < 0, uuid_cmp({last},{high}) > 0, "
            f"uuid_cmp({high},{high}), uuid_cmp(NULL,{high}) IS NULL, uuid_lt({high},{last})"
        ) == [['t', 't', '0', 't', 't']]
        assert peer.query(
            "SELECT uuid_cmp('01000000-0000-0000-0000-000000000000', "
            "'07000000-0000-0000-0000-000000000000'), "
            "uuid_cmp('00000000-0000-0000-0000-0000000000ff', "
            "'00000000-0000-0000-0000-000000000001')"
        ) == [["-6", "254"]]
        assert peer.query(
            "SELECT btfloat48cmp('NaN'::real,'Infinity'::float8), "
            "btfloat84cmp('NaN'::float8,'NaN'::real), "
            "btfloat4cmp('-0'::real,'0'::real), btfloat8cmp(NULL,0::float8) IS NULL, "
            "float48lt(16777216::real,16777217::float8)"
        ) == [['1', '0', '0', 't', 't']]
        assert peer.query(
            "SELECT in_range(3::real,1::real,2::float8,false,true), "
            "in_range('NaN'::float8,0::float8,1::float8,false,true), "
            "in_range(0::float8,'Infinity'::float8,'Infinity'::float8,true,false), "
            "in_range('Infinity'::float8,1e308::float8,1e308::float8,false,true)"
        ) == [['t', 'f', 't', 't']]
        for offset in ("-1", "'NaN'"):
            query = f"SELECT in_range(3::real,1::real,{offset}::float8,false,true)"
            assert cycle(peer, [parse(query), bind(), execute]) == [(b'E', '22013')]
        assert peer.query(
            "SELECT numeric_cmp(1.0,1.00), numeric_cmp('NaN'::numeric,'Infinity'::numeric), "
            "numeric_cmp(NULL,0::numeric) IS NULL, "
            "in_range(0.3::numeric,0.1::numeric,0.2::numeric,false,true), "
            "in_range(0::numeric,'Infinity'::numeric,'Infinity'::numeric,true,false), "
            "in_range('NaN'::numeric,0::numeric,1::numeric,false,true)"
        ) == [['0', '1', 't', 't', 't', 'f']]
        assert peer.query(
            "SELECT in_range('9e131071'::numeric,'9e131071'::numeric,'9e131071'::numeric,false,true), "
            "in_range('9e131071'::numeric,'9e131071'::numeric,'9e131071'::numeric,false,false)"
        ) == [['t', 'f']]
        assert peer.query(
            "SELECT proleakproof FROM pg_proc WHERE oid IN (1718,1769,4141) ORDER BY oid"
        ) == [['f'], ['f'], ['f']]
        for offset in ("-0.1", "'-Infinity'", "'NaN'"):
            query = f"SELECT in_range(0::numeric,0::numeric,{offset}::numeric,false,true)"
            assert cycle(peer, [parse(query), bind(), execute]) == [(b'E', '22013')]
        assert peer.query(
            "SELECT bitcmp(B'0',B'1') < 0, varbitcmp(B'1'::varbit,B'10'::varbit) < 0, "
            "varbitcmp(NULL,B'0'::varbit) IS NULL"
        ) == [['t', 't', 't']]
        # C returns memcmp's result for unequal bytes. Only its sign is defined.
        assert peer.query(
            "SELECT bitcmp(B'0',B'1') < 0, bitcmp(B'11111111',B'00000000') > 0, "
            "varbitcmp(B'1'::varbit,B'11'::varbit) < 0, varbitcmp(B'1'::varbit,B'10'::varbit), "
            "varbitcmp(B'11111111'::varbit,B'111111111'::varbit), "
            "varbitcmp(B'000000000'::varbit,B'000000001'::varbit) < 0"
        ) == [['t', 't', 't', '-1', '-1', 't']]
        assert peer.query(
            "SELECT proname, prosrc, proleakproof FROM pg_proc WHERE oid IN (1596,1672) ORDER BY oid"
        ) == [['bitcmp', 'bitcmp', 't'], ['varbitcmp', 'bitcmp', 't']]
        assert peer.query(
            "SELECT pg_get_function_arguments(1596), pg_get_function_result(1676)"
        ) == [['bit, bit', 'bit']]
        peer.query(
            "CREATE FUNCTION wire_bit_signature(xs bit[], x bit) RETURNS bit[] "
            "LANGUAGE SQL AS $$ SELECT xs $$"
        )
        try:
            assert peer.query(
                "SELECT pg_get_function_arguments(oid), pg_get_function_identity_arguments(oid), "
                "pg_get_function_result(oid) FROM pg_proc WHERE proname = 'wire_bit_signature'"
            ) == [['xs bit[], x bit', 'xs bit[], x bit', 'bit[]']]
        finally:
            peer.query("DROP FUNCTION wire_bit_signature(bit[], bit)")
        for sql, sqlstate in (("SELECT 1 COLLATE pg_catalog.default", '42804'),
                              ("SELECT 'a' COLLATE pg_catalog.no_such_collation", '42704')):
            response = cycle(peer, [parse(sql)], with_message=True)
            assert len(response) == 1 and response[0][:2] == (b'E', sqlstate), (sql, response)


def verify_deferred_project_set_explain(peer):
    source = "SELECT n, generate_series(1,2) FROM (VALUES (3),(1),(2)) AS r(n) ORDER BY n"
    for suffix in ("LIMIT 2", "FETCH FIRST 1 ROW WITH TIES"):
        statement = f"{source} {suffix}"
        assert peer.query(statement) == [["1", "1"], ["1", "2"]]
        plan = json.loads(peer.query(
            "EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, FORMAT JSON) " + statement
        )[0][0])[0]["Plan"]
        assert plan["Node Type"] == "Limit" and plan["Actual Rows"] == 2, plan
        expanded = plan["Plans"][0]
        if expanded["Node Type"] in {"Project", "Result"}:
            expanded = expanded["Plans"][0]
        assert expanded["Node Type"] == "ProjectSet", expanded
        sort = expanded["Plans"][0]
        assert sort["Node Type"] == "Sort", sort
        if suffix == "LIMIT 2":
            assert expanded["Actual Rows"] == 2 and sort["Actual Rows"] == 1, (expanded, sort)


def verify_hash_distinct_on(peer):
    peer.query("CREATE TABLE wire_hash_distinct_on (k int, x xid, a xid[], label text)")
    try:
        peer.query(
            "INSERT INTO wire_hash_distinct_on VALUES "
            "(1,'1','{1}','chosen'),(1,'1','{1}','duplicate'),"
            "(1,'2','{2}','other'),(2,'1','[0:0]={1}','lower'),(1,NULL,NULL,'null chosen')"
        )
        assert {tuple(row) for row in peer.query(
            "SELECT DISTINCT ON (a) a,label FROM wire_hash_distinct_on"
        )} == {("{1}", "chosen"), ("{2}", "other"), ("[0:0]={1}", "lower"), (None, "null chosen")}
        statement = (
            "SELECT DISTINCT ON (k,x) k,x,label FROM wire_hash_distinct_on "
            "ORDER BY k FETCH FIRST 1 ROW WITH TIES"
        )
        assert {tuple(row) for row in peer.query(statement)} == {
            ("1", "1", "chosen"), ("1", "2", "other"), ("1", None, "null chosen")
        }
        plan = json.loads(peer.query("EXPLAIN (COSTS OFF, FORMAT JSON) " + statement)[0][0])[0]["Plan"]
        assert plan["Node Type"] == "Limit", plan
        sort = plan["Plans"][0]
        assert sort["Node Type"] == "Sort" and sort["Plans"][0]["Strategy"] == "Hashed", sort
        assert {tuple(row) for row in peer.query(
            "SELECT DISTINCT ON (k,x) k,x,generate_series(1,2) "
            "FROM wire_hash_distinct_on ORDER BY k"
        )} == {(k, x, value) for k, x in (("1", "1"), ("1", "2"), ("1", None), ("2", "1"))
               for value in ("1", "2")}
        for suffix, sqlstate in (("ORDER BY k, label", "42P10"), ("ORDER BY k, x", "42883")):
            try:
                peer.query("SELECT DISTINCT ON (k,x) k,x,label FROM wire_hash_distinct_on " + suffix)
            except WireError as error:
                assert str(error).startswith(sqlstate), error
            else:
                raise AssertionError(f"expected {sqlstate} for {suffix}")
        peer.query("TRUNCATE wire_hash_distinct_on")
        payload = "x" * 114 + "λ"
        for pass_number in (1, 2):
            peer.query(
                "INSERT INTO wire_hash_distinct_on "
                f"SELECT n,n::text::xid,ARRAY[n::text::xid],'{payload}:{pass_number}' "
                "FROM generate_series(1,1024) g(n)"
            )
        peer.query("SET work_mem = '64kB'")
        for key in ("x", "a"):
            spill = f"SELECT DISTINCT ON ({key}) k,label FROM wire_hash_distinct_on"
            rows = peer.query(spill)
            assert len(rows) == 1024 and {row[0] for row in rows} == {str(n) for n in range(1, 1025)}
            assert all(row[1] == payload + ":1" for row in rows)
            plan = json.loads(peer.query(
                "EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) " + spill
            )[0][0])[0]["Plan"]
            assert plan["Actual Rows"] == 1024 and plan["Strategy"] == "Hashed", plan
            assert plan.get("HashAgg Batches", 0) > 1 or plan.get("Native Spill Written Bytes", 0) > 0, plan
        peer.query("BEGIN")
        peer.query(
            "DECLARE wire_hash_cursor BINARY NO SCROLL CURSOR FOR "
            "SELECT DISTINCT ON (k,x) k,label FROM wire_hash_distinct_on ORDER BY k"
        )
        field = (payload + ":1").encode("utf-8")
        for start, count in ((1, 2), (3, 1022), (1025, 1)):
            response = cycle(peer, [
                parse(f"FETCH FORWARD {count} FROM wire_hash_cursor"),
                bind(results=(1, 1)), frame(b"E", bytes(5)),
            ])
            expected = [
                (b"D", struct.pack("!Hiii", 2, 4, key, len(field)) + field)
                for key in range(start, min(start + count, 1025))
            ]
            assert response == expected, (start, len(response), response[:1])
        peer.query("COMMIT")
    finally:
        if peer.ready_status != b"I":
            peer.query("ROLLBACK")
        peer.query("RESET work_mem")
        peer.query("DROP TABLE wire_hash_distinct_on")


def verify_distinct_on_computed_target_views(peer):
    cases = (
        ("row_number() OVER (PARTITION BY k ORDER BY priority DESC)", "",
         [["1", "1"], ["2", "1"], [None, "1"]]),
        ("sum(priority) OVER w",
         "\n  WINDOW w AS (PARTITION BY k ORDER BY priority DESC ROWS UNBOUNDED PRECEDING)",
         [["1", "2"], ["2", "0"], [None, "2"]]),
        ("sum(priority + 1) OVER (PARTITION BY k ORDER BY priority DESC)", "",
         [["1", "3"], ["2", "1"], [None, "3"]]),
        ("count(*) OVER (PARTITION BY 1::integer ORDER BY 2::integer)", "",
         [["1", "5"], ["2", "5"], [None, "5"]]),
        ("count(*) OVER (PARTITION BY 1.25::numeric ORDER BY 2::integer)", "",
         [["1", "5"], ["2", "5"], [None, "5"]]),
        ("count(*) OVER w", "\n  WINDOW w AS (PARTITION BY true::boolean ORDER BY 2::integer)",
         [["1", "5"], ["2", "5"], [None, "5"]]),
        ("generate_series(1, priority)", "",
         [["1", "1"], ["1", "2"], [None, "1"], [None, "2"]]),
    )
    for target, window, expected in cases:
        definition = (
            f" SELECT DISTINCT ON (k) k,\n    {target} AS n"
            f"\n   FROM wire_distinct_on{window}\n  ORDER BY k, priority DESC;"
        )
        try:
            source = definition.replace("::integer", "").replace("::boolean", "").replace("::numeric", "")
            peer.query("CREATE VIEW wire_distinct_window AS " + source)
            actual = peer.query("SELECT pg_get_viewdef('wire_distinct_window'::regclass, true)")[0][0]
            assert actual == definition, (actual, definition)
            peer.query("CREATE VIEW wire_distinct_window_copy AS " + actual)
            assert peer.query("SELECT * FROM wire_distinct_window") == expected
            assert peer.query("SELECT * FROM wire_distinct_window_copy") == expected
        finally:
            peer.query("DROP VIEW IF EXISTS wire_distinct_window_copy, wire_distinct_window")


def verify_distinct_on_join_views(peer):
    cases = (
        ("JOIN", " ON x.k = y.k", [["1", "3"]]),
        ("JOIN", " USING (k)", [["1", "3"]]),
        ("LEFT JOIN", " ON x.k = y.k AND y.priority > 0",
         [["1", "3"], ["2", None], [None, None]]),
        ("CROSS JOIN", "", [["1", "3"], ["2", "3"], [None, "3"]]),
        ("", "", [["1", "3"], ["2", "3"], [None, "3"]]),
    )
    peer.query("CREATE TABLE wire_distinct_join_input (k int, priority int)")
    try:
        peer.query("INSERT INTO wire_distinct_join_input VALUES (1,4),(1,3),(3,7)")
        for join, condition, expected in cases:
            separator = f"\n     {join} " if join else ",\n    "
            key = "k" if condition.startswith(" USING") else "x.k"
            definition = (
                " SELECT DISTINCT ON (x.k) x.k,\n    y.priority\n   FROM wire_distinct_on x"
                f"{separator}wire_distinct_join_input y{condition}\n  ORDER BY x.k, y.priority;"
            )
            source = definition.replace("x.k", key) if key == "k" else definition
            try:
                peer.query("CREATE VIEW wire_distinct_join AS " + source)
                actual = peer.query("SELECT pg_get_viewdef('wire_distinct_join'::regclass, true)")[0][0]
                assert actual == definition, (actual, definition)
                peer.query("CREATE VIEW wire_distinct_join_copy AS " + actual)
                assert peer.query("SELECT * FROM wire_distinct_join") == expected
                assert peer.query("SELECT * FROM wire_distinct_join_copy") == expected
            finally:
                peer.query("DROP VIEW IF EXISTS wire_distinct_join_copy, wire_distinct_join")
        try:
            peer.query("CREATE VIEW wire_distinct_join AS SELECT DISTINCT ON (k) k, y.priority "
                       "FROM wire_distinct_on x JOIN wire_distinct_join_input y USING (k) "
                       "ORDER BY k, y.priority")
            peer.query("ALTER TABLE wire_distinct_join_input RENAME COLUMN k TO join_key")
            peer.query("ALTER TABLE wire_distinct_join_input ADD COLUMN k int DEFAULT 2")
            actual = peer.query("SELECT pg_get_viewdef('wire_distinct_join'::regclass, true)")[0][0]
            peer.query("CREATE VIEW wire_distinct_join_copy AS " + actual)
            assert peer.query("SELECT * FROM wire_distinct_join") == [["1", "3"]]
            assert peer.query("SELECT * FROM wire_distinct_join_copy") == [["1", "3"]]
        finally:
            peer.query("DROP VIEW IF EXISTS wire_distinct_join_copy, wire_distinct_join")
    finally:
        peer.query("DROP TABLE wire_distinct_join_input")

    try:
        peer.query("CREATE VIEW wire_distinct_join AS SELECT DISTINCT ON (x.oid) x.oid "
                   "FROM pg_class x JOIN pg_attribute y "
                   "ON x.oid = y.attrelid AND x.tableoid <> y.tableoid "
                   "WHERE x.oid = 1259::oid ORDER BY x.oid")
        actual = peer.query("SELECT pg_get_viewdef('wire_distinct_join'::regclass, true)")[0][0]
        assert "x.tableoid <> y.tableoid" in actual, actual
        peer.query("CREATE VIEW wire_distinct_join_copy AS " + actual)
        assert peer.query("SELECT * FROM wire_distinct_join") == [["1259"]]
        assert peer.query("SELECT * FROM wire_distinct_join_copy") == [["1259"]]
    finally:
        peer.query("DROP VIEW IF EXISTS wire_distinct_join_copy, wire_distinct_join")


def verify_distinct_on_cte_views(peer):
    cases = (
        (
            " WITH c AS (\n"
            "         SELECT DISTINCT ON (wire_distinct_on.k) wire_distinct_on.k AS real_k,\n"
            "            wire_distinct_on.priority AS k\n"
            "           FROM wire_distinct_on\n"
            "          GROUP BY wire_distinct_on.k, wire_distinct_on.priority\n"
            "          ORDER BY wire_distinct_on.k, wire_distinct_on.priority\n"
            "        )\n SELECT real_k,\n    k\n   FROM c\n  ORDER BY real_k;",
            [["1", "1"], ["2", "0"], [None, "1"]],
        ),
        (
            " WITH a(x, y) AS MATERIALIZED (\n"
            "         SELECT wire_distinct_on.k,\n"
            "            wire_distinct_on.priority\n"
            "           FROM wire_distinct_on\n"
            "        ), b AS NOT MATERIALIZED (\n"
            "         SELECT a.x,\n            a.y\n           FROM a\n          WHERE a.y > 1\n"
            "        )\n SELECT DISTINCT ON (x) x,\n    y\n   FROM b\n  ORDER BY x, y;",
            [["1", "2"], [None, "2"]],
        ),
        (
            " WITH a AS (\n"
            "         WITH b AS (\n"
            "                 SELECT wire_distinct_on.k,\n"
            "                    'line\nnext'::text AS label\n"
            "                   FROM wire_distinct_on\n"
            "                )\n"
            "         SELECT b.k,\n            b.label\n           FROM b\n"
            "        )\n SELECT DISTINCT ON (k) k,\n    label\n   FROM a\n  ORDER BY k, label;",
            [["1", "line\nnext"], ["2", "line\nnext"], [None, "line\nnext"]],
        ),
        (
            " WITH wire_distinct_on AS (\n"
            "         SELECT wire_distinct_on.k,\n            wire_distinct_on.priority\n"
            "           FROM public.wire_distinct_on\n          WHERE wire_distinct_on.priority < 2\n"
            "        ), b AS (\n"
            "         SELECT wire_distinct_on.k,\n            wire_distinct_on.priority\n"
            "           FROM public.wire_distinct_on\n          WHERE wire_distinct_on.priority > 1\n"
            "        )\n SELECT DISTINCT ON (k) k,\n    priority\n   FROM b\n  ORDER BY k, priority;",
            [["1", "2"], [None, "2"]],
        ),
    )
    for definition, expected in cases:
        try:
            peer.query("CREATE VIEW wire_distinct_cte AS " + definition)
            actual = peer.query("SELECT pg_get_viewdef('wire_distinct_cte'::regclass, true)")[0][0]
            assert actual == definition, (actual, definition)
            peer.query("CREATE VIEW wire_distinct_cte_copy AS " + actual)
            assert peer.query("SELECT * FROM wire_distinct_cte") == expected
            assert peer.query("SELECT * FROM wire_distinct_cte_copy") == expected
        finally:
            peer.query("DROP VIEW IF EXISTS wire_distinct_cte_copy, wire_distinct_cte")


def verify_distinct_on_nested_aliases(peer):
    for alias, renamed in (("t", "t_1"), ('"' + "é" * 31 + '"', '"' + "é" * 30 + '_1"')):
        cte = f"WITH c AS (SELECT {alias}.k FROM wire_distinct_on {alias})"
        body = (f"SELECT DISTINCT ON ({alias}.k) {alias}.k FROM wire_distinct_on {alias} "
                f"CROSS JOIN c ORDER BY {alias}.k")
        expected = (
            f" WITH c AS (\n         SELECT {renamed}.k\n           FROM wire_distinct_on {renamed}\n"
            f"        )\n SELECT DISTINCT ON ({alias}.k) {alias}.k\n   FROM wire_distinct_on {alias}"
            f"\n     CROSS JOIN c\n  ORDER BY {alias}.k;"
        )
        try:
            peer.query(f"CREATE VIEW wire_distinct_alias AS {cte} {body}")
            actual = peer.query("SELECT pg_get_viewdef('wire_distinct_alias'::regclass, true)")[0][0]
            assert actual == expected, (actual, expected)
            peer.query("CREATE VIEW wire_distinct_alias_copy AS " + actual)
            assert peer.query("SELECT * FROM wire_distinct_alias") == [["1"], ["2"], [None]]
            assert peer.query("SELECT * FROM wire_distinct_alias_copy") == [["1"], ["2"], [None]]
        finally:
            peer.query("DROP VIEW IF EXISTS wire_distinct_alias_copy, wire_distinct_alias")


def verify_distinct_on_deep_cte_indentation(peer):
    source = "SELECT k, priority FROM wire_distinct_on WHERE priority > 1"
    for level in reversed(range(7)):
        output = ("SELECT DISTINCT ON (k) k, priority FROM c0 ORDER BY k, priority"
                  if level == 0 else f"SELECT k, priority FROM c{level}")
        source = f"WITH c{level} AS ({source}) {output}"
    expected = "\n".join(
        " " * indent + line for indent, line in (
            (1, "WITH c0 AS ("),
            (9, "WITH c1 AS ("),
            (17, "WITH c2 AS ("),
            (25, "WITH c3 AS ("),
            (33, "WITH c4 AS ("),
            (1, "WITH c5 AS ("),
            (3, "WITH c6 AS ("),
            (5, "SELECT wire_distinct_on.k,"),
            (8, "wire_distinct_on.priority"),
            (7, "FROM wire_distinct_on"),
            (6, "WHERE wire_distinct_on.priority > 1"),
            (4, ")"),
            (3, "SELECT c6.k,"),
            (6, "c6.priority"),
            (5, "FROM c6"),
            (2, ")"),
            (1, "SELECT c5.k,"),
            (4, "c5.priority"),
            (3, "FROM c5"),
            (0, ")"),
            (33, "SELECT c4.k,"),
            (36, "c4.priority"),
            (35, "FROM c4"),
            (32, ")"),
            (25, "SELECT c3.k,"),
            (28, "c3.priority"),
            (27, "FROM c3"),
            (24, ")"),
            (17, "SELECT c2.k,"),
            (20, "c2.priority"),
            (19, "FROM c2"),
            (16, ")"),
            (9, "SELECT c1.k,"),
            (12, "c1.priority"),
            (11, "FROM c1"),
            (8, ")"),
            (1, "SELECT DISTINCT ON (k) k,"),
            (4, "priority"),
            (3, "FROM c0"),
            (2, "ORDER BY k, priority;"),
        )
    )
    try:
        peer.query("CREATE VIEW wire_distinct_deep AS " + source)
        actual = peer.query("SELECT pg_get_viewdef('wire_distinct_deep'::regclass, true)")[0][0]
        assert actual == expected, (actual, expected)
        peer.query("CREATE VIEW wire_distinct_deep_copy AS " + actual)
        assert peer.query("SELECT * FROM wire_distinct_deep") == [["1", "2"], [None, "2"]]
        assert peer.query("SELECT * FROM wire_distinct_deep_copy") == [["1", "2"], [None, "2"]]
    finally:
        peer.query("DROP VIEW IF EXISTS wire_distinct_deep_copy, wire_distinct_deep")


def verify_distinct_on_set_ctes(peer):
    cases = (
        (
            "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 3)",
            " WITH RECURSIVE c(n) AS (\n         SELECT 1 AS \"?column?\"\n        UNION ALL\n"
            "         SELECT c_1.n + 1\n           FROM c c_1\n          WHERE c_1.n < 3\n        )",
            [["1"], ["2"], ["3"]],
        ),
        (
            "WITH RECURSIVE c(n) AS (SELECT 1 UNION SELECT n + 1 FROM c WHERE n < 3)",
            " WITH RECURSIVE c(n) AS (\n         SELECT 1 AS \"?column?\"\n        UNION\n"
            "         SELECT c_1.n + 1\n           FROM c c_1\n          WHERE c_1.n < 3\n        )",
            [["1"], ["2"], ["3"]],
        ),
        (
            "WITH c AS (SELECT 1 AS n UNION ALL (SELECT 2 UNION SELECT 3))",
            " WITH c AS (\n         SELECT 1 AS n\n        UNION ALL (\n"
            "                 SELECT 2\n                UNION\n                 SELECT 3\n        )\n        )",
            [["1"], ["2"], ["3"]],
        ),
        (
            "WITH c AS ((SELECT 1 AS n UNION SELECT 2) UNION ALL SELECT 3)",
            " WITH c AS (\n        (\n                 SELECT 1 AS n\n                UNION\n"
            "                 SELECT 2\n        ) UNION ALL\n         SELECT 3\n        )",
            [["1"], ["2"], ["3"]],
        ),
        (
            "WITH c AS (SELECT 3 AS n UNION ALL SELECT 1 ORDER BY n LIMIT 1)",
            " WITH c AS (\n         SELECT 3 AS n\n        UNION ALL\n         SELECT 1\n"
            "  ORDER BY 1\n LIMIT 1\n        )",
            [["1"]],
        ),
    )
    suffix = "SELECT DISTINCT ON (n) n FROM c ORDER BY n"
    pretty_suffix = "\n SELECT DISTINCT ON (n) n\n   FROM c\n  ORDER BY n;"
    for source, expected, rows in cases:
        try:
            peer.query(f"CREATE VIEW wire_distinct_set_cte AS {source} {suffix}")
            actual = peer.query("SELECT pg_get_viewdef('wire_distinct_set_cte'::regclass, true)")[0][0]
            assert actual == expected + pretty_suffix, (actual, expected + pretty_suffix)
            peer.query("CREATE VIEW wire_distinct_set_cte_copy AS " + actual)
            assert peer.query("SELECT * FROM wire_distinct_set_cte") == rows
            assert peer.query("SELECT * FROM wire_distinct_set_cte_copy") == rows
        finally:
            peer.query("DROP VIEW IF EXISTS wire_distinct_set_cte_copy, wire_distinct_set_cte")

    for source, expected, rows in (
        ("SELECT 1 UNION SELECT 2", ' SELECT 1 AS "?column?"\nUNION\n SELECT 2;', ["1", "2"]),
        (
            "SELECT 1 UNION (SELECT 2 UNION ALL SELECT 3)",
            ' SELECT 1 AS "?column?"\nUNION (\n         SELECT 2\n'
            "        UNION ALL\n         SELECT 3\n);",
            ["1", "2", "3"],
        ),
    ):
        try:
            peer.query("CREATE VIEW wire_distinct_set_cte AS " + source)
            actual = peer.query("SELECT pg_get_viewdef('wire_distinct_set_cte'::regclass, true)")[0][0]
            assert actual == expected, (actual, expected)
            peer.query("CREATE VIEW wire_distinct_set_cte_copy AS " + actual)
            assert peer.query("SELECT * FROM wire_distinct_set_cte_copy ORDER BY 1") == [
                [row] for row in rows
            ]
        finally:
            peer.query("DROP VIEW IF EXISTS wire_distinct_set_cte_copy, wire_distinct_set_cte")

    try:
        peer.query("CREATE VIEW wire_distinct_set_cte(n) AS SELECT NULL AS x UNION ALL SELECT 2 AS y")
        actual = peer.query("SELECT pg_get_viewdef('wire_distinct_set_cte'::regclass, true)")[0][0]
        assert actual == " SELECT NULL::integer AS n\nUNION ALL\n SELECT 2 AS n;", actual
        peer.query("CREATE VIEW wire_distinct_set_cte_copy AS " + actual)
        assert peer.query("SELECT n FROM wire_distinct_set_cte_copy ORDER BY n") == [["2"], [None]]
        assert peer.query("SELECT pg_typeof(n) FROM wire_distinct_set_cte_copy LIMIT 1") == [["integer"]]
    finally:
        peer.query("DROP VIEW IF EXISTS wire_distinct_set_cte_copy, wire_distinct_set_cte")

    try:
        peer.query('CREATE VIEW wire_distinct_set_cte AS SELECT \'a\' COLLATE "C" AS x UNION ALL SELECT \'b\'::text')
        actual = peer.query("SELECT pg_get_viewdef('wire_distinct_set_cte'::regclass, true)")[0][0]
        peer.query("CREATE VIEW wire_distinct_set_cte_copy AS " + actual)
        expected = [['"C"']]
        assert peer.query("SELECT COLLATION FOR (x) FROM wire_distinct_set_cte LIMIT 1") == expected
        assert peer.query("SELECT COLLATION FOR (x) FROM wire_distinct_set_cte_copy LIMIT 1") == expected
    finally:
        peer.query("DROP VIEW IF EXISTS wire_distinct_set_cte_copy, wire_distinct_set_cte")


def verify_distinct_on(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        verify_deferred_project_set_explain(peer)
        verify_hash_distinct_on(peer)
        peer.query("CREATE TABLE wire_distinct_on (k int, label text, priority int)")
        try:
            peer.query("INSERT INTO wire_distinct_on VALUES (1,'low',1),(1,'high',2),"
                       "(2,'next',0),(NULL,'old-null',1),(NULL,'new-null',2)")
            plan = json.loads(peer.query(
                "EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, FORMAT JSON) "
                "SELECT DISTINCT ON (k) k, label FROM wire_distinct_on "
                "ORDER BY k, priority DESC"
            )[0][0])[0]["Plan"]
            assert plan["Node Type"] == "Unique" and plan["Actual Rows"] == 3, plan
            sort = plan["Plans"][0]
            assert sort["Node Type"] == "Sort" and sort["Actual Rows"] == 5, sort
            expanded = json.loads(peer.query(
                "EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, FORMAT JSON) "
                "SELECT DISTINCT ON (k) k, generate_series(1, 2) "
                "FROM wire_distinct_on ORDER BY k, priority DESC"
            )[0][0])[0]["Plan"]
            if expanded["Node Type"] in {"Project", "Result"}:
                expanded = expanded["Plans"][0]
            assert expanded["Node Type"] == "ProjectSet" and expanded["Actual Rows"] == 6, expanded
            unique = expanded["Plans"][0]
            assert unique["Node Type"] == "Unique" and unique["Actual Rows"] == 3, unique
            sort = unique["Plans"][0]
            assert sort["Node Type"] == "Sort" and sort["Actual Rows"] == 5, sort
            statement = (
                "SELECT DISTINCT ON (k + $1) label, priority FROM wire_distinct_on "
                "WHERE priority > $2 ORDER BY k + $1, priority DESC"
            )
            response = cycle(peer, [parse(statement), describe], parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HII", 2, 23, 23)), response
            for args, formats, expected in (
                ((b"2", struct.pack("!i", -1)), (0, 1), [(b"high", 2), (b"next", 0), (b"new-null", 2)]),
                ((struct.pack("!i", -2), b"1"), (1, 0), [(b"high", 2), (b"new-null", 2)]),
            ):
                response = cycle(peer, [bind(args, formats=formats, results=(1, 1)), execute])
                assert response == [
                    (b"D", struct.pack("!Hi", 2, len(label)) + label + struct.pack("!ii", 4, priority))
                    for label, priority in expected
                ], response
            assert peer.query(
                "SELECT DISTINCT ON (k, label) label FROM wire_distinct_on "
                "ORDER BY k FETCH FIRST 1 ROW WITH TIES"
            ) == [["high"], ["low"]]
            assert peer.query(
                "SELECT DISTINCT ON (1) k, count(*) FROM wire_distinct_on "
                "GROUP BY k, label ORDER BY 1, count(*) DESC"
            ) == [["1", "1"], ["2", "1"], [None, "1"]]
            assert peer.query(
                "SELECT DISTINCT ON (k) k, row_number() OVER (ORDER BY priority DESC, label) "
                "FROM wire_distinct_on ORDER BY k, priority DESC"
            ) == [["1", "1"], ["2", "5"], [None, "2"]]
            assert peer.query(
                "SELECT DISTINCT ON (k) k, generate_series(1, 2) FROM wire_distinct_on "
                "ORDER BY k, priority DESC"
            ) == [["1", "1"], ["1", "2"], ["2", "1"], ["2", "2"], [None, "1"], [None, "2"]]
            assert len(peer.query(
                "SELECT DISTINCT ON (k) k, generate_series(1, 2) FROM wire_distinct_on"
            )) == 3
            assert peer.query(
                "SELECT DISTINCT ON (a) a, b FROM (VALUES (1, 2), (1, 1), (2, 4)) AS t(a,b) "
                "ORDER BY a, b, t.a DESC"
            ) == [["1", "1"], ["2", "4"]]
            assert peer.query(
                "SELECT DISTINCT ON ('a'::text) 'a' AS a, x "
                "FROM (VALUES (1), (2)) AS t(x) ORDER BY 1, x"
            ) == [["a", "1"]]
            rows = peer.query(
                "SELECT DISTINCT ON (2) random() AS p, random() AS q, row_number() OVER () AS n "
                "FROM generate_series(1,20) ORDER BY 2"
            )
            chosen_keys = [float(row[1]) for row in rows]
            assert len(chosen_keys) == 20 and chosen_keys == sorted(chosen_keys), rows
            for sql in (
                "SELECT DISTINCT ON (k) label FROM wire_distinct_on ORDER BY priority, k",
                "SELECT DISTINCT ON (1) k, k FROM wire_distinct_on ORDER BY 2",
                'SELECT DISTINCT ON (k) k,x FROM (VALUES (\'a\',1), (\'b\',2)) t(k,x) ORDER BY k COLLATE "default",x',
            ):
                assert cycle(peer, [parse(sql)]) == [(b"E", "42P10")], sql
            peer.query("CREATE VIEW wire_distinct_view AS SELECT DISTINCT ON (k) k, label "
                       "FROM wire_distinct_on ORDER BY k, priority DESC")
            assert peer.query("SELECT pg_get_viewdef('wire_distinct_view'::regclass, true)") == [[
                " SELECT DISTINCT ON (k) k,\n    label\n   FROM wire_distinct_on\n  ORDER BY k, priority DESC;"
            ]]
            definition = peer.query("SELECT pg_get_viewdef('wire_distinct_view'::regclass)")[0][0]
            peer.query("CREATE VIEW wire_distinct_copy AS " + definition)
            expected = [["1", "high"], ["2", "next"], [None, "new-null"]]
            assert peer.query("SELECT * FROM wire_distinct_view") == expected
            assert peer.query("SELECT * FROM wire_distinct_copy") == expected
            peer.query("CREATE VIEW wire_distinct_literal AS SELECT DISTINCT ON (true::boolean) 1 AS x")
            literal = peer.query("SELECT pg_get_viewdef('wire_distinct_literal'::regclass, true)")[0][0]
            peer.query("CREATE VIEW wire_distinct_literal_copy AS " + literal)
            assert peer.query("SELECT * FROM wire_distinct_literal_copy") == [["1"]]
            grouped = ("SELECT DISTINCT ON (k) k,label,count(*) AS n FROM wire_distinct_on "
                       "GROUP BY k,label ORDER BY k,count(*) DESC,label")
            peer.query("CREATE VIEW wire_distinct_grouped AS " + grouped)
            grouped_sql = peer.query("SELECT pg_get_viewdef('wire_distinct_grouped'::regclass, true)")[0][0]
            assert grouped_sql == (
                " SELECT DISTINCT ON (k) k,\n    label,\n    count(*) AS n"
                "\n   FROM wire_distinct_on\n  GROUP BY k, label\n  ORDER BY k, (count(*)) DESC, label;"
            ), grouped_sql
            peer.query("CREATE VIEW wire_distinct_grouped_copy AS " + grouped_sql)
            grouped_rows = peer.query("SELECT * FROM wire_distinct_grouped")
            assert peer.query("SELECT * FROM wire_distinct_grouped_copy") == grouped_rows
            peer.query(
                "CREATE VIEW wire_distinct_ties AS SELECT DISTINCT ON (k,label) k,label "
                "FROM wire_distinct_on ORDER BY k FETCH FIRST 1 ROW WITH TIES"
            )
            ties_sql = peer.query("SELECT pg_get_viewdef('wire_distinct_ties'::regclass, true)")[0][0]
            assert ties_sql.endswith("\n FETCH FIRST (1) ROWS WITH TIES;"), ties_sql
            verify_distinct_on_computed_target_views(peer)
            verify_distinct_on_join_views(peer)
            verify_distinct_on_cte_views(peer)
            verify_distinct_on_nested_aliases(peer)
            verify_distinct_on_deep_cte_indentation(peer)
            verify_distinct_on_set_ctes(peer)
            payload = "x" * 127
            peer.query("INSERT INTO wire_distinct_on "
                       f"SELECT n % 100, '{payload}', n FROM generate_series(1, 3000) AS g(n)")
            peer.query("SET work_mem = '64kB'")
            spill = ("SELECT DISTINCT ON (k) k, priority FROM wire_distinct_on "
                     "WHERE priority > 2 ORDER BY k, priority DESC")
            expected = [["0", "3000"]] + [[str(k), str(2900 + k)] for k in range(1, 100)]
            assert peer.query(spill) == expected
            plan = peer.query("EXPLAIN (ANALYZE, COSTS OFF) " + spill)
            assert any("external" in row[0] and "Sort Method" in row[0] for row in plan), plan
            assert plan[0][0].startswith("Unique ") and "rows=100" in plan[0][0], plan
            assert any(row[0].lstrip().removeprefix("->  ").startswith("Sort ")
                       and "rows=2998" in row[0] for row in plan), plan
            peer.query("BEGIN")
            peer.query("DECLARE wire_distinct_cursor CURSOR FOR " + spill)
            assert peer.query("FETCH FORWARD 2 FROM wire_distinct_cursor") == expected[:2]
            assert peer.query("FETCH FORWARD 98 FROM wire_distinct_cursor") == expected[2:]
            assert peer.query("FETCH FORWARD 1 FROM wire_distinct_cursor") == []
            peer.query("COMMIT")
        finally:
            if peer.ready_status != b"I":
                peer.query("ROLLBACK")
            peer.query("RESET work_mem")
            peer.query("DROP VIEW IF EXISTS wire_distinct_copy, wire_distinct_view, "
                       "wire_distinct_literal_copy, wire_distinct_literal, "
                       "wire_distinct_grouped_copy, wire_distinct_grouped, wire_distinct_ties")
            peer.query("DROP TABLE wire_distinct_on")


def verify_intersection_and_difference(peers):
    execute = frame(b"E", bytes(5))
    name = b"set_intersection"
    describe = frame(b"D", b"S" + name + b"\0")
    cases = (
        ("VALUES (NULL),(NULL),(1),(1),(2) INTERSECT VALUES (NULL),(1),(3) ORDER BY 1",
         [["1"], [None]]),
        ("VALUES (NULL),(NULL),(1),(1),(2) INTERSECT ALL VALUES (NULL),(1),(1),(1),(3) ORDER BY 1",
         [["1"], ["1"], [None]]),
        ("VALUES (NULL),(NULL),(1),(1),(2) EXCEPT VALUES (NULL),(1),(3) ORDER BY 1",
         [["2"]]),
        ("VALUES (NULL),(NULL),(1),(1),(2) EXCEPT ALL VALUES (NULL),(1),(3) ORDER BY 1",
         [["1"], ["2"], [None]]),
        ("SELECT 1 UNION SELECT 2 INTERSECT SELECT 2 ORDER BY 1", [["1"], ["2"]]),
        ("(SELECT 1 UNION SELECT 2) INTERSECT SELECT 2", [["2"]]),
        ("SELECT 1 EXCEPT SELECT 1 UNION SELECT 2 ORDER BY 1", [["2"]]),
        ("SELECT 1 UNION SELECT 2 EXCEPT SELECT 1 ORDER BY 1", [["2"]]),
        ("SELECT count(*) FROM (SELECT FROM generate_series(1,3) INTERSECT ALL "
         "SELECT FROM generate_series(1,2)) q", [["2"]]),
        ("SELECT count(*) FROM (SELECT FROM generate_series(1,3) EXCEPT ALL "
         "SELECT FROM generate_series(1,2)) q", [["1"]]),
        ("SELECT count(*) FROM (SELECT FROM generate_series(1,0) EXCEPT "
         "SELECT FROM generate_series(1,0)) q", [["0"]]),
        ("SELECT x FROM (VALUES ('1'::xid),('1'::xid),('2'::xid)) l(x) INTERSECT ALL "
         "SELECT x FROM (VALUES ('1'::xid),('1'::xid),('3'::xid)) r(x)", [["1"], ["1"]]),
        ("SELECT x FROM (VALUES ('{1}'::xid[]),('{2}'::xid[])) l(x) EXCEPT "
         "SELECT x FROM (VALUES ('{1}'::xid[])) r(x)", [["{2}"]]),
        ("SELECT ROW(1,2) INTERSECT ALL SELECT ROW(1,2)", [["(1,2)"]]),
        ("SELECT '192.0.2.1/24'::inet INTERSECT SELECT '192.0.2.1/24'::inet",
         [["192.0.2.1/24"]]),
        ("SELECT '192.0.2.1/24'::inet EXCEPT SELECT '192.0.2.2/24'::inet",
         [["192.0.2.1/24"]]),
        ("SELECT ARRAY['192.0.2.1/24'::inet] INTERSECT SELECT ARRAY['192.0.2.1/24'::inet]",
         [["{192.0.2.1/24}"]]),
        ("SELECT '=r/postgres'::aclitem INTERSECT SELECT '=r/postgres'::aclitem",
         [["=r/postgres"]]),
        ("SELECT ARRAY['=r/postgres'::aclitem] INTERSECT SELECT ARRAY['=r/postgres'::aclitem]",
         [["{=r/postgres}"]]),
        ("SELECT nspacl FROM pg_namespace WHERE nspname='public'",
         [["{pg_database_owner=UC/pg_database_owner,=U/pg_database_owner}"]]),
        ("SELECT count(*) FROM (SELECT nspacl FROM pg_namespace WHERE nspname='public' "
         "INTERSECT SELECT '{pg_database_owner=UC/pg_database_owner,=U/pg_database_owner}'::aclitem[]) q",
         [["1"]]),
        ("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL "
         "(SELECT i+1 FROM n WHERE i<3 INTERSECT SELECT 2)) SELECT i FROM n ORDER BY i",
         [["1"], ["2"]]),
    )
    for peer in peers:
        for sql, expected in cases:
            try:
                result = peer.query(sql)
            except WireError as error:
                raise AssertionError((sql, error.fields)) from error
            assert result == expected, (sql, result)
        response = cycle(peer, [parse("SELECT $1 INTERSECT SELECT $2::smallint", (0, 0), name),
                                describe], parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HII", 2, 21, 21)), response
        for left, right, expected in ((7, 7, [(b"D", struct.pack("!Hih", 1, 2, 7))]),
                                      (7, 8, []),
                                      (None, None, [(b"D", struct.pack("!Hi", 1, -1))])):
            left = None if left is None else struct.pack("!h", left)
            right = None if right is None else str(right).encode()
            assert cycle(peer, [bind((left, right), (1, 0), (1,), name), execute]) == expected
        response = cycle(peer, [parse("SELECT $1 EXCEPT SELECT $2"), frame(b"D", b"S\0")],
                         parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HII", 2, 25, 25)), response
        for sql, state in (
            ("SELECT '{}'::json INTERSECT SELECT '{}'::json", "42883"),
            ("SELECT 1 EXCEPT SELECT 1, 2", "42601"),
            ("SELECT 1 INTERSECT SELECT 'a'::text", "42804"),
            ("SELECT ROW(1,2), '1'::xid INTERSECT SELECT ROW(1,2), '1'::xid", "0A000"),
            ("SELECT ROW(1), '=r/postgres'::aclitem "
             "INTERSECT SELECT ROW(1), '=r/postgres'::aclitem", "0A000"),
            ("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL "
             "(SELECT i+1 FROM n INTERSECT ALL SELECT 2)) SELECT i FROM n", "42P19"),
            ("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL "
             "(SELECT 2 EXCEPT SELECT i+1 FROM n)) SELECT i FROM n", "42P19"),
        ):
            assert cycle(peer, [parse(sql), bind(), execute]) == [(b"E", state)], sql
        assert cycle(peer, [parse("SELECT 1 AS x INTERSECT SELECT 1 ORDER BY x+1")],
                     with_message=True) == [(b"E", "0A000", "invalid UNION/INTERSECT/EXCEPT ORDER BY clause")]
        ((explain,),) = peer.query("EXPLAIN (ANALYZE, FORMAT JSON) SELECT 1 INTERSECT ALL SELECT 1")
        plan = json.loads(explain)[0]["Plan"]
        assert (plan["Node Type"], plan["Command"], plan["Actual Rows"]) == ("SetOp", "Intersect All", 1)
        for child in plan["Plans"]:
            if child["Node Type"] == "Append":
                assert (child["Actual Loops"], child["Actual Rows"]) == (1, 2)
        peer.query("BEGIN")
        try:
            peer.query("SET LOCAL work_mem = '64kB'")
            payload = "a" * 127
            assert peer.query("""
                SELECT count(*) FROM (
                    SELECT i, '=r/postgres'::aclitem FROM generate_series(1,4096) g(i)
                    INTERSECT
                    SELECT i, '=r/postgres'::aclitem FROM generate_series(2049,4096) g(i)
                ) g
            """) == [["2048"]]
            assert peer.query(f"""
                SELECT count(*) FROM (
                    SELECT i, '{payload}' AS payload FROM generate_series(1,4096) g(i)
                    EXCEPT ALL
                    SELECT i, '{payload}' AS payload FROM generate_series(2049,4096) g(i)
                ) g
            """) == [["2048"]]
            assert peer.query(f"""
                SELECT count(*) FROM (
                    SELECT ROW(i, '{payload}'::text) FROM generate_series(1,4096) g(i)
                    EXCEPT ALL
                    SELECT ROW(i, '{payload}'::text) FROM generate_series(2049,4096) g(i)
                ) g
            """) == [["2048"]]
            peer.query("CREATE VIEW set_operation_wire AS "
                       "SELECT 1 AS value UNION SELECT 2 INTERSECT SELECT 2")
            definition = peer.query("SELECT pg_get_viewdef('set_operation_wire'::regclass)")[0][0]
            assert "INTERSECT" in definition
            assert sorted(peer.query(definition)) == [["1"], ["2"]]
        finally:
            peer.query("ROLLBACK")


def verify_text_side_parameters(peers):
    name = b"text_side"
    describe = frame(b"D", b"S" + name + b"\0")
    execute = frame(b"E", bytes(5))
    sql = "SELECT left($1, $2), right($1, $2)"
    value = "éA🌍B"
    for peer in peers:
        response = cycle(peer, [parse(sql, (0, 0), name), describe], parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HII", 2, 25, 23)), response
        for count, formats, expected in (
            (2, (0, 1), ("éA", "🌍B")),
            (-1, (1, 0), ("éA🌍", "A🌍B")),
            (0, (0, 1), ("", "")),
            (-2147483648, (1, 0), ("", "")),
            (2147483647, (0, 1), (value, value)),
            (None, (1, 0), (None, None)),
        ):
            encoded = None if count is None else (
                struct.pack("!i", count) if formats[1] else str(count).encode()
            )
            fields = bytearray(struct.pack("!H", 2))
            for result in expected:
                data = b"" if result is None else result.encode()
                fields.extend(struct.pack("!i", -1 if result is None else len(data)))
                fields.extend(data)
            assert cycle(peer, [bind((value.encode(), encoded), formats, (1,), name), execute]) == [
                (b"D", fields)
            ]
        assert peer.query("""
            SELECT oid, prosrc, obj_description(oid, 'pg_proc') FROM pg_proc
            WHERE oid IN ('left(text,integer)'::regprocedure, 'right(text,integer)'::regprocedure)
            ORDER BY oid
        """) == [["3060", "text_left", "extract the first n characters"],
                 ["3061", "text_right", "extract the last n characters"]]


def verify_bare_projection_parameters(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        response = cycle(
            peer, [parse("SELECT $1 AS value"), describe, bind((b"hello",)), execute],
            parameter_description=True,
        )
        assert response == [
            (b"t", struct.pack("!HI", 1, 25)),
            (b"T", b"\x00\x01value\0" + struct.pack("!IhIhih", 0, 0, 25, -1, -1, 0)),
            (b"D", struct.pack("!Hi5s", 1, 5, b"hello")),
        ], response
        assert cycle(
            peer, [parse("SELECT $1 AS value", (705,)), describe, bind((b"hello",)), execute],
            parameter_description=True,
        ) == response
        response = cycle(peer, [parse("SELECT $1::integer, $1"), describe],
                         parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HI", 1, 23)), response
        assert cycle(peer, [parse("SELECT $1, $1::integer")]) == [(b"E", "42P08")]
        for sql, oids in (("SELECT 1", (705,)), ("SELECT $2::integer", (705, 0)),
                          ("SELECT $1 IS NULL", (705,))):
            assert cycle(peer, [parse(sql, oids)]) == [(b"E", "42P18")]
        response = cycle(peer, [parse("SELECT $1::integer, $2", (705, 25)), describe],
                         parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HII", 2, 23, 25))
        for value, input_format, text_value, expected in (
            (struct.pack("!i", 7), 1, b"hello", 7),
            (b"-42", 0, b"again", -42),
        ):
            response = cycle(
                peer, [bind((value, text_value), formats=(input_format, 0), results=(1, 0)), execute]
            )
            assert response == [(b"D", struct.pack("!Hiii", 2, 4, expected, len(text_value)) + text_value)]
        for sql in ("SELECT $1 ORDER BY $1::integer", "SELECT $1 HAVING $1::boolean"):
            response = cycle(peer, [parse(sql)])
            assert response == [(b"E", "42P08")], (sql, response)
        for sort in ("value", "$1"):
            response = cycle(
                peer, [parse(f"SELECT $1 AS value ORDER BY {sort}"), describe, bind((b"hello",)), execute],
                parameter_description=True,
            )
            assert response[0] == (b"t", struct.pack("!HI", 1, 25)), response
            assert response[-1] == (b"D", struct.pack("!Hi5s", 1, 5, b"hello")), response
        response = cycle(peer, [parse("SELECT $1 ORDER BY $1, $1::integer"), describe,
                                bind((b"7",)), execute], parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HI", 1, 25)), response
        assert response[-1] == (b"D", struct.pack("!Hi1s", 1, 1, b"7")), response
        for oids in ((), (0,), (705,)):
            for sql in (
                "SELECT $1 IS NULL, (SELECT $1::integer)",
                "SELECT (SELECT $1 IS NULL), $1::integer",
                "SELECT $1 IS NULL, COALESCE($1, 1)",
            ):
                response = cycle(peer, [parse(sql, oids)])
                assert response == [(b"E", "42P08")], (sql, oids, response)
            sql = "SELECT $1::integer AS value, (SELECT $1 IS NULL) AS missing"
            response = cycle(peer, [parse(sql, oids), describe], parameter_description=True)
            assert response == [
                (b"t", struct.pack("!HI", 1, 23)),
                (b"T", b"\x00\x02value\0" + struct.pack("!IhIhih", 0, 0, 23, 4, -1, 0)
                 + b"missing\0" + struct.pack("!IhIhih", 0, 0, 16, 1, -1, 0)),
            ], response
            for value, input_format, expected in (
                (b"-42", 0, struct.pack("!HiiiB", 2, 4, -42, 1, 0)),
                (struct.pack("!i", 7), 1, struct.pack("!HiiiB", 2, 4, 7, 1, 0)),
                (None, 1, struct.pack("!HiiB", 2, -1, 1, 1)),
            ):
                response = cycle(peer, [bind((value,), (input_format,), (1,)), execute])
                assert response == [(b"D", expected)], (sql, oids, response)


def verify_grouped_aggregate_filter(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT count(*), count(*) FILTER (WHERE NULL), "
            "array_agg(v ORDER BY v DESC) FILTER (WHERE v > 1) "
            "FROM generate_series(1,3) AS s(v)"
        ) == [["3", "0", "{3,2}"]]
        assert peer.query(
            "SELECT v, count(*) FILTER (WHERE false) "
            "FROM generate_series(1,3) AS s(v) GROUP BY v ORDER BY v"
        ) == [["1", "0"], ["2", "0"], ["3", "0"]]
        assert peer.query(
            "SELECT sum(1/v) FILTER (WHERE v<>0) FROM generate_series(0,2) AS s(v)"
        ) == [["1"]]
        assert peer.query(
            "SELECT array_agg(v ORDER BY 1/v) FILTER (WHERE v<>0) "
            "FROM generate_series(0,2) AS s(v)"
        ) == [["{2,1}"]]
        for sql, expected in (
            ("SELECT sum($1) FILTER (WHERE $1::integer > 1)", "42725"),
            ("SELECT abs(1) FILTER (WHERE true)", "42809"),
            ("SELECT count(*) FILTER (WHERE sum(1) > 0)", "42803"),
            ("SELECT count(*) FILTER (WHERE generate_series(1,2) > 0)", "0A000"),
        ):
            result = cycle(peer, [parse(sql)])
            assert result == [(b"E", expected)], (sql, result)
        invalid_filter = [(b"E", "42804", "argument of FILTER must be type boolean, not type integer")]
        for call in ("abs(1)", "unknown_filter_call(1)", "rank()", "rank(1)"):
            over = " OVER ()" if call.startswith("rank(") else ""
            sql = f"SELECT {call} FILTER (WHERE 1){over}"
            assert cycle(peer, [parse(sql)], with_message=True) == invalid_filter, sql
        for call, over in (("abs", ""), ("rank", " OVER ()")):
            sql = f"SELECT {call}(missing_column) FILTER (WHERE 1){over}"
            assert cycle(peer, [parse(sql)]) == [(b"E", "42703")], sql
        result = cycle(peer, [parse("SELECT count(*) FILTER (WHERE $1)"), describe],
                       parameter_description=True)
        assert result[0] == (b"t", struct.pack("!HI", 1, 16)), result
        for value, input_format, count in ((b"t", 0, 1), (b"\0", 1, 0), (None, 1, 0)):
            result = cycle(peer, [bind((value,), (input_format,), (1,)), execute])
            assert result == [(b"D", struct.pack("!Hiq", 1, 8, count))], result
        assert peer.query(
            "CREATE VIEW grouped_filter_wire AS "
            "SELECT count(*) FILTER (WHERE v > 1) AS n "
            "FROM generate_series(1,3) AS s(v)"
        ) == []
        try:
            [[definition]] = peer.query("SELECT pg_get_viewdef('grouped_filter_wire'::regclass)")
            assert "FILTER" in definition.upper(), definition
            assert peer.query(definition) == peer.query("SELECT n FROM grouped_filter_wire") == [["2"]]
        finally:
            assert peer.query("DROP VIEW grouped_filter_wire") == []


def verify_window_aggregate_filter(peers):
    reference, native = peers
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    spill_sql = (
        "SELECT v, count(*) FILTER (WHERE v % 2 = 0) OVER (ORDER BY v RANGE 2 PRECEDING), "
        "sum(length(payload)) FILTER (WHERE v % 2 = 0) OVER (ORDER BY v RANGE 2 PRECEDING) "
        f"FROM (SELECT v, '{'x' * 5000}' || v::text AS payload "
        "FROM generate_series(1,150) AS s(v)) AS data ORDER BY v"
    )
    for peer in (reference, native):
        assert peer.query(
            "SELECT v, count(*) FILTER (WHERE v>1) OVER (), "
            "count(*) FILTER (WHERE v>1) OVER "
            "(ORDER BY v ROWS BETWEEN CURRENT ROW AND CURRENT ROW), "
            "sum(1/v) FILTER (WHERE v<>0) OVER (ORDER BY v RANGE 1 PRECEDING) "
            "FROM generate_series(0,3) AS s(v) ORDER BY v"
        ) == [["0", "2", "0", None], ["1", "2", "0", "1"],
              ["2", "2", "1", "1"], ["3", "2", "1", "0"]]
        assert peer.query(
            "SELECT id, count(*) FILTER (WHERE keep) OVER w, "
            "sum(v) FILTER (WHERE keep) OVER w, count(v) FILTER (WHERE keep) OVER w "
            "FROM (VALUES (1,10,true),(2,20,false),(3,30,NULL),(4,NULL,true),(5,50,true)) "
            "AS data(id,v,keep) WINDOW w AS (ORDER BY id RANGE 1 PRECEDING) ORDER BY id"
        ) == [["1", "1", "10", "1"], ["2", "1", "10", "1"],
              ["3", "0", None, "0"], ["4", "1", None, "0"], ["5", "2", "50", "1"]]
        result = cycle(peer, [parse("SELECT count(*) FILTER (WHERE $1) OVER ()"), describe],
                       parameter_description=True)
        assert result[0] == (b"t", struct.pack("!HI", 1, 16)), result
        for value, input_format, count in ((b"t", 0, 1), (b"\0", 1, 0), (None, 1, 0)):
            result = cycle(peer, [bind((value,), (input_format,), (1,)), execute])
            assert result == [(b"D", struct.pack("!Hiq", 1, 8, count))], result
        peer.query("SET work_mem = '64kB'")
        try:
            rows = peer.query(spill_sql)
            expected = []
            for value in range(1, 151):
                eligible = [v for v in range(max(1, value - 2), value + 1) if v % 2 == 0]
                total = sum(5000 + len(str(v)) for v in eligible)
                expected.append([str(value), str(len(eligible)), str(total) if eligible else None])
            assert rows == expected
            if peer is native:
                [[document]] = peer.query("EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) " + spill_sql)
                assert json.loads(document)[0]["Native Peak Temp Bytes"] > 0, document
        finally:
            peer.query("RESET work_mem")
        assert peer.query(
            "CREATE VIEW window_filter_wire AS "
            "SELECT v, count(*) FILTER (WHERE v > 1) OVER (ORDER BY v) AS n "
            "FROM generate_series(1,3) AS s(v)"
        ) == []
        try:
            [[definition]] = peer.query("SELECT pg_get_viewdef('window_filter_wire'::regclass)")
            assert "FILTER" in definition.upper(), definition
            expected = [["1", "0"], ["2", "1"], ["3", "2"]]
            assert peer.query(definition) == peer.query("SELECT * FROM window_filter_wire ORDER BY v") == expected
        finally:
            assert peer.query("DROP VIEW window_filter_wire") == []


def verify_aggregate_parameter_inference(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, oid, value, formats, expected in (
            ("SELECT min($1), max($1) FROM (VALUES (1), (2)) AS v(x)",
             25, "żółć".encode(), (1,), [["żółć", "żółć"]]),
            ("SELECT max($1), min(NULL), max('z')",
             25, None, (), [[None, None, "z"]]),
            ("SELECT min($1) OVER ()", 25, b"window", (), [["window"]]),
            ("SELECT min($1), $1::bigint", 25, b"42", (), [["42", "42"]]),
            ("SELECT $1::bigint, max($1)", 20, struct.pack("!q", 1 << 40),
             (1,), [[str(1 << 40), str(1 << 40)]]),
        ):
            for oids in ((), (0,), (705,), (oid,)):
                response = cycle(peer, [parse(sql, oids), describe, bind((value,), formats), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, oids, response)
                assert [peer.data_row(body) for kind, body in response if kind == b"D"] == expected, (
                    sql, oids, response
                )
        for expression, state in (
            ("sum($1)", "42725"),
            ("avg($1)", "42725"),
            ("array_agg($1)", "42725"),
            ("sum($1) OVER ()", "42725"),
            ("json_agg($1)", "42804"),
            ("count($1)", "42P18"),
        ):
            for oids in ((), (0,), (705,)):
                response = cycle(peer, [parse("SELECT " + expression, oids)])
                assert response == [(b"E", state)], (expression, oids, response)


def verify_collated_projection_parameters(peers):
    execute = frame(b"E", bytes(5))
    describe = frame(b"D", b"S\0")
    for peer in peers:
        for suffix in ("", " ORDER BY 1", " GROUP BY 1", " ORDER BY label", " GROUP BY label"):
            sql = 'SELECT $1 COLLATE "C" AS label' + suffix
            for oids in ((), (0,)):
                for value in (b"example", None):
                    response = cycle(peer, [parse(sql, oids), describe, bind((value,), (1,)), execute],
                                     parameter_description=True)
                    assert response[0] == (b"t", struct.pack("!HI", 1, 25)), (sql, response)
                    assert response[-1][0] == b"D", (sql, response)
                    assert peer.data_row(response[-1][1]) == [None if value is None else value.decode()], sql
        for sql in (
            'SELECT pg_collation_for((SELECT $1 COLLATE "POSIX" COLLATE "C" ORDER BY 1))',
            'SELECT pg_collation_for(label) '
            'FROM (SELECT $1 COLLATE "POSIX" COLLATE "C" AS label ORDER BY 1) AS source',
        ):
            response = cycle(peer, [parse(sql), describe, bind((b"example",)), execute],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HI", 1, 25)), (sql, response)
            assert response[-1][0] == b"D" and peer.data_row(response[-1][1]) == ['"C"'], (sql, response)
        for sql, oids, state in (
            ('SELECT $1 COLLATE "C", $1::varchar', (), "42P08"),
            ('SELECT $1 COLLATE "C"', (23,), "42804"),
            ('SELECT $1 COLLATE "missing_collation"', (), "42704"),
        ):
            assert cycle(peer, [parse(sql, oids)]) == [(b"E", state)], sql


def verify_collated_parameter_coercion(peers):
    execute = frame(b"E", bytes(5))
    statement = b"collated_coercion"
    describe = frame(b"D", b"S" + statement + b"\0")
    for peer in peers:
        for sql, oid, binary_value, expected in (
            ('SELECT ($1 COLLATE "C")::integer', 23, struct.pack("!i", 7), ["7"]),
            ('SELECT $1 COLLATE "C" = 7', 23, struct.pack("!i", 7), ["t"]),
            ('SELECT 8 > $1 COLLATE "C"', 23, struct.pack("!i", 7), ["t"]),
            ('SELECT $1 COLLATE "C" = \'7\'', 25, b"7", ["t"]),
            ('SELECT pg_collation_for(($1 COLLATE "POSIX" COLLATE "C")::varchar)',
             1043, b"7", ['"C"']),
        ):
            for oids in ((), (0,)):
                try:
                    response = cycle(peer, [parse(sql, oids, statement), describe],
                                     parameter_description=True)
                    assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, response)
                    for value, input_format, row in ((binary_value, 1, expected), (b"7", 0, expected)):
                        response = cycle(peer, [bind((value,), (input_format,), statement=statement), execute])
                        assert len(response) == 1 and response[0][0] == b"D", (sql, response)
                        assert peer.data_row(response[0][1]) == row, (sql, response)
                finally:
                    cycle(peer, [frame(b"C", b"S" + statement + b"\0")])
        for sql, oids in (
            ('SELECT ($1 COLLATE "C")::integer', (23,)),
            ('SELECT $1 COLLATE "C" = 7, $1 COLLATE "C" = 7', ()),
        ):
            assert cycle(peer, [parse(sql, oids)]) == [(b"E", "42804")], sql


def verify_collated_expression_parameters(peers):
    execute = frame(b"E", bytes(5))
    describe = frame(b"D", b"S\0")
    for peer in peers:
        for sql, oid, value, expected in (
            ('SELECT 1 WHERE $1 COLLATE "C"', 16, b"true", ["1"]),
            ('SELECT NOT ($1 COLLATE "C")', 16, b"true", ["f"]),
            ('SELECT 1 LIMIT $1 COLLATE "C"', 20, b"1", ["1"]),
            ('SELECT 1 OFFSET $1 COLLATE "C"', 20, b"0", ["1"]),
            ('SELECT COALESCE($1 COLLATE "C", 1)', 23, b"2", ["2"]),
            ('SELECT CASE WHEN $1 COLLATE "C" THEN 1 ELSE 2 END', 16, b"true", ["1"]),
            ('SELECT CASE WHEN true THEN $1 COLLATE "C" ELSE 1 END', 23, b"2", ["2"]),
            ('SELECT CASE 2 WHEN $1 COLLATE "C" THEN 1 ELSE 0 END', 23, b"2", ["1"]),
            ('SELECT CASE $1 COLLATE "POSIX" WHEN \'x\' COLLATE "C" THEN 1 ELSE 0 END',
             25, b"x", ["1"]),
            ('SELECT GREATEST($1 COLLATE "C", 1)', 23, b"2", ["2"]),
            ('SELECT ARRAY[$1 COLLATE "C", 1]', 23, b"2", ["{2,1}"]),
            ('SELECT $1 COLLATE "C" IN (SELECT 2)', 23, b"2", ["t"]),
            ('SELECT $1 COLLATE "C" IN (1, 2)', 23, b"2", ["t"]),
            ('SELECT $1 COLLATE "C" = ANY (ARRAY[1, 2])', 23, b"2", ["t"]),
            ('SELECT \'x\'::text = ANY($1 COLLATE "C")', 1009, b"{x,y}", ["t"]),
            ('SELECT 1 = ANY($1 COLLATE "C")', 1007, b"{1,2}", ["t"]),
            ('SELECT ROW($1 COLLATE "C", 2) = ROW(1, 2)', 23, b"1", ["t"]),
            ('SELECT ROW(1, $1 COLLATE "C") < ROW(1, 2)', 23, b"1", ["t"]),
            ('SELECT ROW($1 COLLATE "C") IS DISTINCT FROM ROW(1)', 23, b"2", ["t"]),
            ('SELECT $1 COLLATE "C" LIKE \'x\'', 25, b"x", ["t"]),
            ('SELECT length($1 COLLATE "C")', 25, b"example", ["7"]),
            ('SELECT abs($1 COLLATE "C")', 701, b"-2", ["2"]),
            ('SELECT random(min => $1 COLLATE "C", max => 7::bigint)', 20, b"7", ["7"]),
            ('SELECT pg_catalog.random(max => $1 COLLATE "C", min => 7)', 23, b"7", ["7"]),
            ('SELECT random(7, $1)', 23, b"7", ["7"]),
            ('SELECT random(min => $1 COLLATE "C", max => 7::numeric)', 1700, b"7", ["7"]),
            ('SELECT $1 COLLATE "C" + 1', 23, b"2", ["3"]),
            ('SELECT 7 - $1 COLLATE "C"', 23, b"2", ["5"]),
            ('SELECT $1 COLLATE "C" << 1', 23, b"2", ["4"]),
            ('SELECT \'{"k": true}\'::jsonb ? $1 COLLATE "C"', 25, b"k", ["t"]),
        ):
            response = cycle(peer, [parse(sql, (0,)), describe, bind((value,)), execute],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, response)
            assert response[-1][0] == b"D" and peer.data_row(response[-1][1]) == expected, (sql, response)
        ambiguous = 'SELECT random(min => $1 COLLATE "C", max => $2)'
        assert cycle(peer, [parse(ambiguous)]) == [(b"E", "42725")]


def verify_activity_client_endpoint(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        rows = peer.query(
            "SELECT attname, attnum, atttypid FROM pg_catalog.pg_attribute "
            "WHERE attrelid = 'pg_catalog.pg_stat_activity'::regclass AND attnum > 0 ORDER BY attnum"
        )
        columns = (
            ("datid", 26), ("datname", 19), ("pid", 23), ("leader_pid", 23), ("usesysid", 26),
            ("usename", 19), ("application_name", 25), ("client_addr", 869), ("client_hostname", 25),
            ("client_port", 23), ("backend_start", 1184), ("xact_start", 1184), ("query_start", 1184),
            ("state_change", 1184), ("wait_event_type", 25), ("wait_event", 25), ("state", 25),
            ("backend_xid", 28), ("backend_xmin", 28), ("query_id", 20), ("query", 25), ("backend_type", 25),
        )
        assert rows == [[name, str(number), str(oid)] for number, (name, oid) in enumerate(columns, 1)], rows
        rows = peer.query(
            "SELECT leader_pid IS NULL, client_hostname IS NULL "
            "FROM pg_catalog.pg_stat_activity WHERE pid = pg_backend_pid()"
        )
        assert rows == [["t", "t"]], rows
        port = peer.socket.getsockname()[1]
        sql = ("SELECT client_addr, pg_typeof(client_addr), client_port "
               "FROM pg_catalog.pg_stat_activity WHERE pid = pg_backend_pid()")
        response = cycle(peer, [parse(sql), bind(), execute])
        assert len(response) == 1 and response[0][0] == b"D", response
        assert peer.data_row(response[0][1]) == ["127.0.0.1", "inet", str(port)], response
        sql = "SELECT client_addr, client_port FROM pg_catalog.pg_stat_activity WHERE pid = pg_backend_pid()"
        address = bytes((2, 32, 0, 4)) + socket.inet_aton("127.0.0.1")
        assert cycle(peer, [parse(sql), bind(results=(1,)), execute]) == [
            (b"D", struct.pack("!Hi", 2, len(address)) + address + struct.pack("!ii", 4, port))
        ]
        sql = "SELECT client_addr FROM pg_catalog.pg_stat_get_activity(pg_backend_pid())"
        assert cycle(peer, [parse(sql), bind(results=(1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, len(address)) + address)
        ]
        sql = ("SELECT client_addr = $1 FROM pg_catalog.pg_stat_activity "
               "WHERE pid = pg_backend_pid()")
        assert cycle(peer, [parse(sql), bind((address,), (1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, 1) + b"t")
        ]
        sql = ("SELECT backend_start, backend_start <= query_start "
               "FROM pg_catalog.pg_stat_activity WHERE pid = pg_backend_pid()")
        previous = None
        for _ in range(2):
            response = cycle(peer, [parse(sql), bind(results=(1,)), execute])
            assert len(response) == 1 and response[0][0] == b"D", response
            fields, start_length, start, order_length, ordered = struct.unpack("!HiqiB", response[0][1])
            assert (fields, start_length, order_length, ordered) == (2, 8, 1, 1), response
            assert start > 0 and (previous is None or start == previous), response
            previous = start


def verify_activity_database_identity(peers):
    for peer in peers:
        sql = ("SELECT a.datname, pg_typeof(a.datid), a.datid = d.oid "
               "FROM pg_catalog.pg_stat_activity a JOIN pg_catalog.pg_database d ON a.datname = d.datname "
               "WHERE a.pid = pg_backend_pid()")
        assert peer.query(sql) == [["postgres", "oid", "t"]]
        port = peer.socket.getpeername()[1]
        with contextlib.closing(RawConnection(port, replication=True)) as sender:
            pid = struct.unpack_from("!I", sender.backend_key_data)[0]
            assert peer.query(f"SELECT datid, datname FROM pg_stat_activity WHERE pid = {pid}") == [
                [None, None]
            ]


def verify_activity_transaction_identity(peers):
    execute = frame(b"E", bytes(5))
    for observer in peers:
        observer.query("CREATE TABLE activity_xid_probe (id integer PRIMARY KEY)")
        try:
            with contextlib.closing(RawConnection(observer.socket.getpeername()[1])) as target:
                pid = struct.unpack_from("!I", target.backend_key_data)[0]
                assert observer.query(f"SELECT state, state_change IS NOT NULL "
                                      f"FROM pg_stat_activity WHERE pid = {pid}") == [["idle", "t"]]
                sql = f"SELECT backend_xid FROM pg_stat_activity WHERE pid = {pid}"
                target.query("BEGIN")
                target.query("SELECT 1")
                assert observer.query(sql) == [[None]]
                target.query("INSERT INTO activity_xid_probe VALUES (7)")
                xid, = target.query("SELECT pg_current_xact_id_if_assigned()::text")[0]
                assert xid is not None and observer.query(sql) == [[xid]]
                assert cycle(observer, [parse(sql), bind(results=(1,)), execute]) == [
                    (b"D", struct.pack("!HiI", 1, 4, int(xid) & 0xFFFFFFFF))
                ]
                target.query("SAVEPOINT activity_probe")
                target.query("INSERT INTO activity_xid_probe VALUES (8)")
                target.query("ROLLBACK TO SAVEPOINT activity_probe")
                assert observer.query(sql) == [[xid]]
                target.query("COMMIT")
                assert observer.query(sql) == [[None]]
                target.query("BEGIN")
                target.query("INSERT INTO activity_xid_probe VALUES (9)")
                assert observer.query(sql) != [[None]]
                target.query("ROLLBACK")
                assert observer.query(sql) == [[None]]
        finally:
            observer.query("DROP TABLE activity_xid_probe")


def verify_activity_snapshot_horizon(peers):
    execute = frame(b"E", bytes(5))
    for observer in peers:
        with contextlib.closing(RawConnection(observer.socket.getpeername()[1])) as target:
            pid = struct.unpack_from("!I", target.backend_key_data)[0]
            sql = f"SELECT backend_xmin, backend_xid FROM pg_stat_activity WHERE pid = {pid}"
            assert observer.query(sql) == [[None, None]]
            target.query("BEGIN")
            target.query("SELECT 1")
            assert observer.query(sql) == [[None, None]]
            target.query("ROLLBACK")

            target.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
            assert observer.query(sql) == [[None, None]]
            target.query("SELECT 1")
            xmin, xid = observer.query(sql)[0]
            assert xmin is not None and xid is None
            target.query("SELECT 2")
            assert observer.query(sql) == [[xmin, None]]
            assert cycle(observer, [parse(sql), bind(results=(1,)), execute]) == [
                (b"D", struct.pack("!HiIi", 2, 4, int(xmin), -1))
            ]
            target.query("COMMIT")
            assert observer.query(sql) == [[None, None]]

            target.query("BEGIN")
            portal = b"activity_xmin_probe"
            bounded = frame(b"E", portal + b"\0" + struct.pack("!I", 1))
            response = cycle(target, [parse("SELECT i FROM generate_series(1, 3) AS s(i)"),
                                      bind(portal=portal), bounded])
            assert len(response) == 1 and target.data_row(response[0][1]) == ["1"], response
            xmin, xid = observer.query(sql)[0]
            assert xmin is not None and xid is None
            assert cycle(target, [frame(b"C", b"P" + portal + b"\0")]) == []
            assert observer.query(sql) == [[None, None]]
            target.query("ROLLBACK")


def verify_temporal_random_parameters(peers):
    execute = frame(b"E", bytes(5))
    describe = frame(b"D", b"S\0")
    for peer in peers:
        for type_name, oid, value, binary_value in (
            ("date", 1082, "2000-01-02", struct.pack("!i", 1)),
            ("timestamp", 1114, "2000-01-01 00:00:00.000001", struct.pack("!q", 1)),
            ("timestamptz", 1184, "2000-01-01 00:00:00.000001+00", struct.pack("!q", 1)),
        ):
            sql = f"SELECT pg_catalog.random(max => $1 COLLATE \"C\", min => '{value}'::{type_name})"
            for oids in ((), (0,)):
                response = cycle(peer, [parse(sql, oids), describe,
                                        bind((binary_value,), (1,), (1,)), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, response)
                assert response[-1] == (b"D", struct.pack("!Hi", 1, len(binary_value)) + binary_value), (
                    sql, response,
                )
            for minimum, maximum, message in (
                (value, "-infinity", "lower bound must be less than or equal to upper bound"),
                ("-infinity", value, "lower and upper bounds must be finite"),
                (value, "infinity", "lower and upper bounds must be finite"),
            ):
                sql = f"SELECT random('{minimum}'::{type_name}, '{maximum}'::{type_name})"
                assert cycle(peer, [parse(sql), bind(), execute], with_message=True) == [
                    (b"E", "22023", message)
                ], sql


def verify_collated_set_and_values_parameters(peers):
    execute = frame(b"E", bytes(5))
    describe = frame(b"D", b"S\0")
    for peer in peers:
        for sql, oid, expected in (
            ('VALUES ($1 COLLATE "C"), (\'x\'::text)', 25, [["7"], ["x"]]),
            ('VALUES (1), ($1 COLLATE "C")', 23, [["1"], ["7"]]),
            ('VALUES ($1 COLLATE "C") UNION ALL SELECT \'x\'::text', 25, [["7"], ["x"]]),
            ('(SELECT $1 COLLATE "C" ORDER BY 1) UNION ALL SELECT \'x\'::text', 25, [["7"], ["x"]]),
            ('(SELECT $1 COLLATE "C" GROUP BY 1) UNION ALL SELECT \'x\'::text', 25, [["7"], ["x"]]),
        ):
            for oids in ((), (0,)):
                response = cycle(peer, [parse(sql, oids), describe, bind((b"7",)), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, response)
                assert [peer.data_row(body) for kind, body in response[2:] if kind == b"D"] == expected, (
                    sql, response,
                )
        for sql, state in (
            ('SELECT $1 COLLATE "C" UNION ALL SELECT 1', "42P18"),
            ('SELECT $1 COLLATE "C" UNION ALL SELECT \'x\'::text', "42P18"),
            ('SELECT $1 COLLATE "C" UNION ALL SELECT $1::integer', "42P08"),
            ('SELECT $1::integer UNION ALL SELECT $1 COLLATE "C"', "42804"),
            ('SELECT $1 COLLATE "C" UNION SELECT \'x\'::text COLLATE "POSIX"', "42P21"),
            ('VALUES ($1 COLLATE "C") UNION ALL SELECT 1', "42804"),
        ):
            assert cycle(peer, [parse(sql)]) == [(b"E", state)], sql


def verify_collated_assignment_parameters(peers):
    execute = frame(b"E", bytes(5))
    describe = frame(b"D", b"S\0")
    for peer in peers:
        peer.query("CREATE TABLE collated_assignment (t text, n integer PRIMARY KEY)")
        try:
            for sql, types, inputs, expected in (
                ('INSERT INTO collated_assignment VALUES ($1 COLLATE "C", $2 COLLATE "C") RETURNING t, n',
                 (25, 23), (b"one", b"1"), ["one", "1"]),
                ('UPDATE collated_assignment SET n = $1 COLLATE "C" RETURNING n',
                 (23,), (b"2",), ["2"]),
                ('INSERT INTO collated_assignment VALUES (\'x\', 2) '
                 'ON CONFLICT (n) DO UPDATE SET t = $1 COLLATE "C" RETURNING t',
                 (25,), (b"changed",), ["changed"]),
                ('INSERT INTO collated_assignment(n) SELECT ($1 COLLATE "C")::integer RETURNING n',
                 (23,), (b"3",), ["3"]),
            ):
                response = cycle(peer, [parse(sql), describe, bind(inputs), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!H" + "I" * len(types), len(types), *types)), (
                    sql, response,
                )
                assert response[-1][0] == b"D" and peer.data_row(response[-1][1]) == expected, (sql, response)
            for selection, state, message in (
                ('n) SELECT $1 COLLATE "C"', "XX000",
                 "failed to find conversion function from unknown to integer"),
                ('n) SELECT $1 COLLATE "C" FROM generate_series(1,2)', "XX000",
                 "failed to find conversion function from unknown to integer"),
                ('t) SELECT $1 COLLATE "C"', "42P18", "could not determine data type of parameter $1"),
                ('n) SELECT $1 COLLATE "C" UNION ALL SELECT 1', "42P18",
                 "could not determine data type of parameter $1"),
                ('n) SELECT $1 COLLATE "C" ORDER BY 1', "42804",
                 'column "n" is of type integer but expression is of type text'),
            ):
                statement = "INSERT INTO collated_assignment(" + selection
                assert cycle(peer, [parse(statement)], with_message=True) == [(b"E", state, message)]
        finally:
            peer.query("DROP TABLE collated_assignment")


def verify_derived_relation_parameter_slots(peers):
    sql = ("SELECT s.x, t.y FROM (SELECT $1::integer AS x) AS s "
           "CROSS JOIN LATERAL (SELECT $2::bigint + s.x AS y) AS t")
    execute = frame(b"E", bytes(5))
    describe = frame(b"D", b"S\0")
    for peer in peers:
        for oids in ((), (23,), (0, 0)):
            response = cycle(peer, [parse(sql, oids), describe, bind((b"7", b"4294967296")), execute],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HII", 2, 23, 20)), response
            assert response[-1][0] == b"D" and peer.data_row(response[-1][1]) == ["7", "4294967303"], response


def verify_quantified_subquery_parameter_inference(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, oid, text_value, binary_value, expected in (
            ("SELECT $1 IN (SELECT 7)", 23, b"7", struct.pack("!i", 7), b"\x01"),
            ("SELECT $1 NOT IN (SELECT 7::bigint)", 20, b"9", struct.pack("!q", 9), b"\x01"),
            ("SELECT $1 > ALL (SELECT 7::smallint)", 21, b"6", struct.pack("!h", 6), b"\x00"),
            ("SELECT $1 = ANY (SELECT '7'::varchar)", 25, b"7", b"7", b"\x01"),
            ("SELECT $1 IN (SELECT $1::bigint)", 20, b"9", struct.pack("!q", 9), b"\x01"),
        ):
            for oids in ((), (0,)):
                statement = b"quantified_subquery"
                try:
                    describe = frame(b"D", b"S" + statement + b"\0")
                    description = cycle(peer, [parse(sql, oids, statement), describe],
                                        parameter_description=True)
                    assert description[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, description)
                    for value, input_format, result in (
                        (binary_value, 1, expected), (text_value, 0, expected), (None, 0, None),
                    ):
                        response = cycle(peer, [bind((value,), (input_format,), (1,), statement), execute])
                        field = struct.pack("!Hi", 1, -1 if result is None else 1)
                        assert response == [(b"D", field + (result or b""))], (sql, response)
                finally:
                    cycle(peer, [frame(b"C", b"S" + statement + b"\0")])
        assert cycle(peer, [parse("SELECT $1 IN (SELECT '{}'::json)")]) == [(b"E", "42883")]
        assert cycle(peer, [parse("SELECT $1 IS NULL, $1 IN (SELECT 7)")]) == [(b"E", "42P08")]


def verify_type_neutral_parameter_occurrences(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, state in (
            ("SELECT $1 IS NULL WHERE false", "42P18"),
            ("SELECT $1 IS NULL, $1::int", "42P08"),
            ('SELECT $1 COLLATE "C" IS NULL', "42P18"),
            ('SELECT $1 COLLATE "C" IS NULL, $1::text', "42P08"),
            ('SELECT $1 COLLATE "missing_collation" IS NULL', "42704"),
            ("SELECT $1 IS DISTINCT FROM NULL, $1::int", "42P08"),
            ("SELECT ROW($1) IS NULL", "42P18"),
            ("SELECT ROW($1) IS NULL, $1::int", "42P08"),
            ("SELECT ROW(ROW($1)) IS NULL, $1::int", "42P08"),
            ("SELECT ROW($1) IS DISTINCT FROM NULL, $1::int", "42P08"),
            ("SELECT ROW($1, $1::int)", "42P08"),
            ("SELECT ROW(ROW($1)) = ROW(ROW($1::int))", "42P08"),
            ("SELECT (SELECT $1 IS NULL), $1::int", "42P08"),
            ("SELECT CASE WHEN $1 IS NULL THEN 1 ELSE $1::int END", "42P08"),
            ("SELECT $1 IS NULL, $1::int, $2 IS NULL", "42P08"),
            ("SELECT count($1), $1::int", "42P08"),
            ("SELECT count($1) OVER (), $1::int", "42P08"),
            ("SELECT count($1 ORDER BY $1::int)", "42P08"),
            ("SELECT count($1 ORDER BY $2)", "42P18"),
            ("SELECT count(DISTINCT $1 ORDER BY $1::int)", "42P10"),
        ):
            assert cycle(peer, [parse(sql, (0,))]) == [(b"E", state)], sql
        for sql, oid, value, expected in (
            ("SELECT $1::int, $1 IS NULL", 23, None, [None, "t"]),
            ("SELECT $1::int, $1 IS NOT DISTINCT FROM NULL", 23, b"7", ["7", "f"]),
            ("SELECT $1::int, ROW($1) IS NULL, ROW($1, 2) IS NOT NULL, ROW(ROW($1)) IS NOT NULL",
             23, None, [None, "t", "f", "t"]),
            ("SELECT $1::int, (ROW($1)).f1", 23, b"7", ["7", "7"]),
            ("SELECT $1::int, count($1)", 23, b"7", ["7", "1"]),
            ("SELECT count(DISTINCT $1)", 25, b"text", ["1"]),
            ("SELECT count($1 ORDER BY $1)", 25, None, ["0"]),
        ):
            for oids in ((), (0,), (oid,)):
                response = cycle(peer, [parse(sql, oids), describe, bind((value,)), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, oids, response)
                assert response[-1][0] == b"D", (sql, oids, response)
                assert peer.data_row(response[-1][1]) == expected, (sql, oids, response)


def verify_array_overload_inference(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, state in (
            ("SELECT $1 @> $2", "42725"),
            ("SELECT $1 <@ $1", "42725"),
            ("SELECT $1 && NULL", "42725"),
            ("SELECT '{}' <@ $1", "42725"),
            ("SELECT $1 && 1", "42883"),
            ("SELECT 1 @> $1", "42883"),
            ("SELECT $1 && NULL::jsonb", "42883"),
            ("SELECT array_length($1, 1)", "42804"),
            ("SELECT array_lower($1, $2)", "42804"),
            ("SELECT array_dims($1)", "42804"),
            ("SELECT array_ndims($1)", "42804"),
            ("SELECT cardinality($1)", "42804"),
            ("SELECT array_to_string($1, ',')", "42804"),
            ("SELECT to_jsonb($1)", "42804"),
            ("SELECT unnest($1)", "42725"),
        ):
            for oids in ((), (0,)):
                response = cycle(peer, [parse(sql, oids)])
                assert response == [(b"E", state)], (sql, oids, response)
        for sql, oid, value, input_formats, expected in (
            ("SELECT ARRAY[1] && $1", 1007, b"{1,2}", (), "t"),
            ("SELECT $1 <@ ARRAY[1]", 1007, b"{2}", (), "f"),
            ("SELECT $1 @> NULL::jsonb", 3802, b"{}", (), None),
            ("SELECT array_lower('[3:4]={1,2}'::integer[], $1)",
             23, struct.pack("!i", 1), (1,), "3"),
        ):
            for oids in ((), (0,), (oid,)):
                response = cycle(peer, [parse(sql, oids), describe, bind((value,), input_formats), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, oids, response)
                assert response[-1][0] == b"D", (sql, response)
                assert peer.data_row(response[-1][1]) == [expected], (sql, response)


def verify_subscript_inference(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for expression, type_name in (
            ("$1[$2]", "unknown"),
            ("$1[$2:$3]", "unknown"),
            ('($1 COLLATE "C")[1]', "unknown"),
            ("('x')[1]", "unknown"),
            ("(NULL)[1]", "unknown"),
            ("('x'::text)[1]", "text"),
            ("(1::int)[2]", "integer"),
        ):
            response = cycle(peer, [parse("SELECT " + expression)], with_message=True)
            assert response == [
                (b"E", "42804", f"cannot subscript type {type_name} because it does not support subscripting")
            ], (expression, response)
        for type_oid, value in ((30, b"1 2 3"), (22, b"1 2 3")):
            sql = "SELECT ($1)[$2:$3]"
            response = cycle(peer, [parse(sql, (type_oid,)), frame(b"D", b"S\x00")],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HIII", 3, type_oid, 23, 23)), response
            for args, formats, expected in (
                ((value, b"0", b"1"), (), "{1,2}"),
                ((value, struct.pack("!i", 1), struct.pack("!i", 2)), (0, 1, 1), "{2,3}"),
            ):
                response = cycle(peer, [bind(args, formats), execute])
                assert response == [(b"D", struct.pack("!Hi", 1, len(expected)) + expected.encode())], response
        query = "SELECT ($1)[$2][$3]"
        response = cycle(peer, [parse(query, (3802, 0, 23)), frame(b"D", b"S\x00")],
                         parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HIII", 3, 3802, 25, 23)), response
        for key, index, value in ((b"k", -1, b"\x01null"), (b"k", 0, b"\x014"),
                                  (b"missing", 0, None), (None, 0, None)):
            response = cycle(peer, [
                bind((b'{"k":[4,null]}', key, struct.pack("!i", index)), (0, 0, 1), (1,)), execute,
            ])
            expected = (struct.pack("!Hi", 1, -1) if value is None
                        else struct.pack("!Hi", 1, len(value)) + value)
            assert response == [(b"D", expected)], (key, index, response)
        for expression, message in (
            ("(NULL::jsonb)[$1:$2]", "jsonb subscript does not support slices"),
            ("(NULL::jsonb)[$1::bigint]", "subscript type bigint is not supported"),
        ):
            response = cycle(peer, [parse("SELECT " + expression)], with_message=True)
            assert response == [(b"E", "42804", message)], (expression, response)
        assert peer.query(
            """SELECT ('{"k":[4,5]}'::jsonb)['k'::varchar][1::smallint],
                      ('{"0":4}'::jsonb)[0], ('[4,5]'::jsonb)['1'],
                      ('null'::jsonb)[0], (NULL::jsonb)['k']"""
        ) == [["5", "4", "5", None, None]]


def verify_jsonb_subscript_assignment(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE TABLE wire_jsonb_update (id int PRIMARY KEY, doc jsonb)")
        try:
            peer.query("""INSERT INTO wire_jsonb_update VALUES
                       (1,NULL), (2,'{}'), (3,'[0,1]'), (4,'{"k":true}'), (5,NULL)""")
            sql = "UPDATE wire_jsonb_update SET doc[$1][$2]=$3 WHERE id=$4 RETURNING doc"
            response = cycle(peer, [parse(sql, (0, 23)), frame(b"D", b"S\x00")],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HIIII", 4, 25, 23, 3802, 23)), response
            for args, formats, expected in (
                ((b"k", b"2", b"7", b"1"), (), b'\x01{"k": [null, null, 7]}'),
                ((b"k", struct.pack("!i", 1), b"\x01false", struct.pack("!i", 2)),
                 (0, 1, 1, 1), b'\x01{"k": [null, false]}'),
            ):
                response = cycle(peer, [bind(args, formats, (1,)), execute])
                assert response == [(b"D", struct.pack("!Hi", 1, len(expected)) + expected)], response
            response = cycle(peer, [parse("UPDATE wire_jsonb_update SET doc[1]=$1 WHERE id=$1")],
                             with_message=True)
            assert response == [
                (b"E", "42804", 'subscripted assignment to "doc" requires type jsonb '
                                'but expression is of type integer')
            ], response
            assert peer.query("UPDATE wire_jsonb_update SET doc[2]=NULL WHERE id=5 RETURNING doc") == [
                ["[null, null, null]"]
            ]
            assert peer.query("UPDATE wire_jsonb_update SET doc[-1]='9' WHERE id=3 RETURNING doc") == [
                ["[0, 9]"]
            ]
            assert peer.query(
                "INSERT INTO wire_jsonb_update VALUES (2,'[7]') ON CONFLICT (id) DO UPDATE "
                "SET doc['other']=excluded.doc RETURNING doc"
            ) == [['{"k": [null, false], "other": [7]}']]
            assert peer.query(
                "UPDATE wire_jsonb_update SET doc['other']='0', doc['old']=doc['other'] "
                "WHERE id=2 RETURNING doc"
            ) == [['{"k": [null, false], "old": [7], "other": 0}']]
            for assignment, row, state, message in (
                ("doc[NULL]='5'", 2, "22004", "jsonb subscript in assignment must not be null"),
                ("doc['k']['a']='5'", 4, "22023", "cannot replace existing key"),
                ("doc[-3]='5'", 3, "22023", "path element at position 1 is out of range: -3"),
                ("doc['bad']='5'", 3, "22P02", 'path element at position 1 is not an integer: "bad"'),
                ("doc[1:2]='5'", 3, "42804", "jsonb subscript does not support slices"),
                ("doc['x']=DEFAULT", 2, "0A000", "cannot set an array element to DEFAULT"),
                ("id[1]=1", 2, "42804", "cannot subscript type integer because it does not support subscripting"),
            ):
                response = cycle(peer, [parse(f"UPDATE wire_jsonb_update SET {assignment} WHERE id={row}"),
                                        bind(), execute], with_message=True)
                assert response == [(b"E", state, message)], (assignment, response)
            assert peer.query("SELECT doc FROM wire_jsonb_update WHERE id IN (3,4) ORDER BY id") == [
                ["[0, 9]"], ['{"k": true}'],
            ]
        finally:
            peer.query("DROP TABLE wire_jsonb_update")


def verify_insert_subscript_assignment(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_subscript_insert (n int DEFAULT 55, a int[] DEFAULT ARRAY[10], j jsonb)")
        peer.query("CREATE SEQUENCE wire_subscript_order")
        try:
            assert peer.query(
                "INSERT INTO wire_subscript_insert (a[-2:0]) SELECT ARRAY[7,8,9] RETURNING a::text"
            ) == [["[-2:0]={7,8,9}"]]
            assert peer.query(
                "INSERT INTO wire_subscript_insert (a[2][4], j['x'][2]) VALUES (7, 'true') "
                "RETURNING a::text,j::text"
            ) == [["[2:2][4:4]={{7}}", '{"x": [null, null, true]}']]
            assert peer.query(
                "INSERT INTO wire_subscript_insert (a[2], n, a[4]) VALUES "
                "(nextval('wire_subscript_order'),nextval('wire_subscript_order'),nextval('wire_subscript_order')), "
                "(nextval('wire_subscript_order'),nextval('wire_subscript_order'),nextval('wire_subscript_order')) "
                "RETURNING a::text,n"
            ) == [["[2:4]={1,NULL,3}", "2"], ["[2:4]={4,NULL,6}", "5"]]
            assert peer.query(
                "INSERT INTO wire_subscript_insert (a[2], n) VALUES (9, DEFAULT), (8, 77) RETURNING a::text,n"
            ) == [["[2:2]={9}", "55"], ["[2:2]={8}", "77"]]
            sql = "INSERT INTO wire_subscript_insert (a[$1]) VALUES ($2) RETURNING a::text"
            response = cycle(peer, [parse(sql, (0,)), frame(b"D", b"S\x00")],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HII", 2, 23, 23)), response
            response = cycle(peer, [bind((struct.pack("!i", 3), struct.pack("!i", 8)), (1, 1)),
                                    frame(b"E", bytes(5))])
            expected = b"[3:3]={8}"
            assert response == [(b"D", struct.pack("!Hi", 1, len(expected)) + expected)], response
            for target, values, state, message in (
                ("a,a[2]", "ARRAY[1],9", "42701", 'column "a" specified more than once'),
                ("a[2]", "DEFAULT", "0A000", "cannot set an array element to DEFAULT"),
                ("n.f", "7", "42804",
                 'cannot assign to field "f" of column "n" because its type integer is not a composite type'),
                ("n.f,n", "7,8", "42701", 'column "n" specified more than once'),
                ("n.f", "DEFAULT", "0A000", "cannot set a subfield to DEFAULT"),
            ):
                sql = f"INSERT INTO wire_subscript_insert ({target}) VALUES ({values})"
                response = cycle(peer, [parse(sql)], with_message=True)
                assert response == [(b"E", state, message)], (sql, response)
            assert peer.query("SELECT count(*) FROM wire_subscript_insert") == [["7"]]
            peer.query("ALTER SEQUENCE wire_subscript_order RESTART WITH 1")
            peer.query("ALTER TABLE wire_subscript_insert ADD COLUMN b int[]")
            peer.query(
                "ALTER TABLE wire_subscript_insert ALTER COLUMN n SET DEFAULT nextval('wire_subscript_order')"
            )
            assert peer.query(
                "INSERT INTO wire_subscript_insert "
                "(b[nextval('wire_subscript_order')],a[nextval('wire_subscript_order')]) "
                "VALUES (7,8),(9,10) RETURNING n,a::text,b::text"
            ) == [["1", "[2:2]={8}", "[3:3]={7}"], ["4", "[5:5]={10}", "[6:6]={9}"]]
        finally:
            peer.query("DROP TABLE wire_subscript_insert")
            peer.query("DROP SEQUENCE wire_subscript_order")


def verify_array_dimensions_and_cardinality(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        sql = "SELECT pg_catalog.array_ndims($1), pg_catalog.cardinality($1), pg_catalog.array_dims($1)"
        assert cycle(peer, [parse(sql, (1007,))]) == []
        binary = (
            struct.pack("!7i", 2, 1, 23, 2, -2, 2, 4)
            + struct.pack("!7i", 4, 1, -1, 4, 3, 4, 4)
        )
        for value, formats, fields in (
            (b"[3:4]={1,NULL}", (), (1, 2, b"[3:4]")),
            (b"{1}", (), (1, 1, b"[1:1]")),
            (b"{}", (), (None, 0, None)),
            (None, (), (None, None, None)),
            (binary, (1,), (2, 4, b"[-2:-1][4:5]")),
        ):
            rank, count, dims = fields
            expected = struct.pack("!H", 3)
            for value_bytes in (None if rank is None else struct.pack("!i", rank),
                                None if count is None else struct.pack("!i", count), dims):
                expected += (struct.pack("!i", -1) if value_bytes is None
                             else struct.pack("!i", len(value_bytes)) + value_bytes)
            response = cycle(peer, [bind((value,), formats, results=(1,)), execute])
            assert response == [(b"D", expected)], (sql, value, response)
        vector = (
            "SELECT array_ndims($1), cardinality($1), array_lower($1, 1), array_dims($1), "
            "array_ndims(proargtypes), cardinality(proargtypes), array_lower(proargtypes, 1), "
            "array_dims(proargtypes) "
            "FROM pg_catalog.pg_proc WHERE oid IN (748, 1598) ORDER BY oid"
        )
        parsed = cycle(peer, [parse(vector, (22,))], with_message=True)
        assert parsed == [], parsed
        for value, count in ((b"", 0), (b"-32768 32767", 2)):
            response = cycle(peer, [bind((value,)), execute])
            assert [peer.data_row(data) for kind, data in response if kind == b"D"] == [
                ["1", str(count), "0", f"[0:{count - 1}]", "1", "1", "0", "[0:0]"],
                ["1", str(count), "0", f"[0:{count - 1}]", "1", "0", "0", "[0:-1]"],
            ], response
        metadata = (
            "SELECT oid, prosrc FROM pg_catalog.pg_proc "
            "WHERE oid IN (747, 748, 3179) ORDER BY oid"
        )
        response = cycle(peer, [parse(metadata), bind(), execute])
        assert [peer.data_row(data) for kind, data in response if kind == b"D"] == [
            ["747", "array_dims"], ["748", "array_ndims"], ["3179", "array_cardinality"]
        ], response


def verify_numeric_overload_inference(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, state in (
            ("SELECT trunc($1)", "42725"),
            ("SELECT pg_catalog.trunc($1)", "42725"),
            ("SELECT width_bucket($1, $1)", "42P08"),
            ("SELECT width_bucket($1, 2)", "42883"),
        ):
            for oids in ((), (0,)):
                assert cycle(peer, [parse(sql, oids)]) == [(b"E", state)], (sql, oids)
        for sql, types, values, formats, expected in (
            ("SELECT trunc($1, 1)", (1700,), (b"4.23",), (), "4.2"),
            ("SELECT width_bucket($1, ARRAY[1,2])", (23,), (struct.pack("!i", 2),), (1,), "2"),
            ("SELECT width_bucket(5, $1)", (1007,), (b"{1,5,9}",), (), "2"),
            ("SELECT width_bucket($1, $2)", (25, 1009), (b"b", b"{a,c}"), (), "1"),
            ("SELECT width_bucket($1::bigint, $2)", (20, 1016),
             (b"2147483648", b"{1,2147483647,2147483648}"), (), "3"),
        ):
            for oids in ((), (0,) * len(types), types):
                response = cycle(peer, [parse(sql, oids), describe, bind(values, formats), execute],
                                 parameter_description=True)
                metadata = struct.pack("!H" + "I" * len(types), len(types), *types)
                assert response[0] == (b"t", metadata), (sql, oids, response)
                assert response[-1][0] == b"D", (sql, oids, response)
                assert peer.data_row(response[-1][1]) == [expected], (sql, oids, response)


def verify_numeric_alias_catalog(peers):
    oids = (
        155, 156, 207, 221, 228, 229, 230, 231, 232, 233, 234, 945, 1230,
        1251, 1253, 1339, 1704, *range(1718, 1728), 1729, 1731, 1733, 1735,
        1737, 1739, 1764, 1766, 1767, 1769, 1771, *range(1892, 1910), 1915,
        1980, 3281, 5042, 5043,
    )
    query = (
        "SELECT oid, proname, proargtypes, prorettype, prosrc, provolatile, proparallel, "
        "proisstrict, proleakproof, pg_function_is_visible(oid), obj_description(oid, 'pg_proc') "
        "FROM pg_catalog.pg_proc WHERE oid IN (" + ", ".join(map(str, oids)) + ") ORDER BY oid"
    )
    expected = None
    for peer in peers:
        rows = peer.query(query)
        assert [int(row[0]) for row in rows] == list(oids), rows
        if expected is None:
            expected = rows
        else:
            assert rows == expected, (rows, expected)
        assert peer.query(
            "SELECT 'pg_catalog.dsqrt(double precision)'::regprocedure::oid, "
            "'pg_catalog.int8shl(bigint,integer)'::regprocedure::oid, "
            "pg_catalog.dsqrt(9::float8), pg_catalog.int8shl(3::bigint, 2)"
        ) == [["230", "1908", "3", "12"]]
        assert peer.query(
            "SELECT 'pg_catalog.numeric_add(numeric,numeric)'::regprocedure::oid, "
            "pg_catalog.numeric_add(1.20, 2.30), pg_catalog.numeric_eq(1.0, 1.00), "
            "pg_catalog.scale(pg_catalog.trim_scale(2.300))"
        ) == [["1724", "3.50", "t", "1"]]


def verify_grouping_parameter_clause_order(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, expected in (
            ("SELECT COALESCE($1, 1), count(*) GROUP BY $1", ["7", "1"]),
            ("SELECT sum(COALESCE($1, 1)) GROUP BY $1", ["7"]),
            ("SELECT count(*) WHERE $1::int > 0 GROUP BY $1", ["1"]),
            ("SELECT count(*) GROUP BY $1 HAVING $1 > 0 ORDER BY $1", ["1"]),
            ("SELECT count(*) GROUP BY $1 ORDER BY $1 + 1", ["1"]),
            ("SELECT count(*) GROUP BY $1 ORDER BY $1::int", ["1"]),
        ):
            for oids in ((), (0,)):
                response = cycle(peer, [parse(sql, oids), describe, bind((b"7",)), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!HI", 1, 23)), (sql, response)
                assert response[-1][0] == b"D", (sql, response)
                assert peer.data_row(response[-1][1]) == expected, (sql, response)
        for sql in (
            "SELECT $1 IS NULL, count(*) GROUP BY $1::int",
            "SELECT $1 AS key, count(*) WHERE $1::int > 0 GROUP BY key",
        ):
            assert cycle(peer, [parse(sql)]) == [(b"E", "42P08")], sql
        for sql, state in (
            ("SELECT (SELECT sum(v.x)) AS a FROM (VALUES (1), (2)) AS v(x) GROUP BY a", "42803"),
            ("SELECT DISTINCT 1 GROUP BY missing_column ORDER BY 2 + 3", "42703"),
            ("SELECT sum(x) AS a, min(x) AS a FROM (VALUES (1), (2)) AS v(x) GROUP BY a", "42702"),
            ("SELECT count(*) FROM (VALUES (1)) v(x) GROUP BY absent ORDER BY x::text::json", "42883"),
            ("SELECT count(*) GROUP BY absent ORDER BY 1.2", "42601"),
        ):
            assert cycle(peer, [parse(sql)]) == [(b"E", state)], sql
        for sql, expected in (
            ("SELECT abs(1) GROUP BY abs", ["1"]),
            ("SELECT (SELECT 4 AS n) GROUP BY n", ["4"]),
        ):
            response = cycle(peer, [parse(sql), bind(), execute])
            assert response[-1][0] == b"D" and peer.data_row(response[-1][1]) == expected, (
                sql, response
            )
        sql = "SELECT x + 1.2, count(*) FROM (VALUES (1), (2)) v(x) GROUP BY x + 1.2 ORDER BY 1"
        response = cycle(peer, [parse(sql), bind(), execute])
        assert [peer.data_row(body) for kind, body in response if kind == b"D"] == [
            ["2.2", "1"], ["3.2", "1"],
        ], response
        sql = (
            "SELECT k, (SELECT sum(v.x)), count(*) "
            "FROM (VALUES (1,2), (1,3), (2,7)) AS v(k,x) GROUP BY k, k ORDER BY k"
        )
        response = cycle(peer, [parse(sql), bind(), execute])
        assert [peer.data_row(body) for kind, body in response if kind == b"D"] == [
            ["1", "5", "2"], ["2", "7", "1"],
        ], response


def verify_correlated_grouped_expressions(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for expression in ("(SELECT v.x + $1)", "(SELECT (SELECT v.x + $1))"):
            sql = (
                f"SELECT {expression}, count(*) FROM (VALUES (1), (2), (2)) v(x) "
                "GROUP BY v.x + $1 ORDER BY 1"
            )
            response = cycle(peer, [parse(sql), describe, bind((b"7",)), execute],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HI", 1, 23)), (sql, response)
            assert [peer.data_row(body) for kind, body in response if kind == b"D"] == [
                ["8", "1"], ["9", "2"],
            ], (sql, response)
        sql = (
            "SELECT (SELECT w.x + 1 FROM (VALUES (9)) w(x)), count(*) "
            "FROM (VALUES (1), (2), (2)) v(x) GROUP BY v.x + 1 ORDER BY v.x + 1"
        )
        response = cycle(peer, [parse(sql), bind(), execute])
        assert [peer.data_row(body) for kind, body in response if kind == b"D"] == [
            ["10", "1"], ["10", "2"],
        ], response
        sql = "SELECT (SELECT v.x + 2), count(*) FROM (VALUES (1), (2)) v(x) GROUP BY v.x + 1"
        assert cycle(peer, [parse(sql)]) == [(b"E", "42803")], sql
        for key, addend in (
            ("(SELECT v.x)", 0),
            ("1 + (SELECT v.x)", 1),
            ("(SELECT w.x + v.x FROM (VALUES (10)) w(x))", 10),
            ("(WITH a AS (SELECT v.x AS n) SELECT n FROM a)", 0),
        ):
            sql = (
                f"SELECT (SELECT {key}), count(*) FROM (VALUES (1), (2), (2)) v(x) "
                f"GROUP BY {key} ORDER BY 1"
            )
            response = cycle(peer, [parse(sql), bind(), execute])
            assert [peer.data_row(body) for kind, body in response if kind == b"D"] == [
                [str(1 + addend), "1"], [str(2 + addend), "2"],
            ], (sql, response)
        sql = (
            "WITH a AS (SELECT 5 AS n) "
            "SELECT (SELECT (SELECT n FROM a) + v.x), count(*) "
            "FROM (VALUES (1), (2), (2)) v(x) GROUP BY (SELECT n FROM a) + v.x ORDER BY 1"
        )
        response = cycle(peer, [parse(sql), bind(), execute])
        assert [peer.data_row(body) for kind, body in response if kind == b"D"] == [
            ["6", "1"], ["7", "2"],
        ], response
        sql = (
            "SELECT (SELECT (SELECT v.x + 1)), count(*) FROM (VALUES (1), (2)) v(x) "
            "GROUP BY (SELECT v.x + 2)"
        )
        assert cycle(peer, [parse(sql)]) == [(b"E", "42803")], sql
        peer.query("CREATE SEQUENCE correlated_group_key_seq")
        try:
            sql = (
                "SELECT (SELECT nextval('correlated_group_key_seq')), count(*) "
                "FROM (VALUES (1), (2), (3)) v(x) "
                "GROUP BY nextval('correlated_group_key_seq') ORDER BY 1"
            )
            response = cycle(peer, [parse(sql), bind(), execute])
            assert [peer.data_row(body) for kind, body in response if kind == b"D"] == [
                ["1", "1"], ["2", "1"], ["3", "1"],
            ], response
            assert peer.query("SELECT currval('correlated_group_key_seq')") == [["3"]]
        finally:
            peer.query("DROP SEQUENCE correlated_group_key_seq")


def verify_window_parameter_clause_order(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, oid, expected in (
            ("SELECT rank() OVER (ORDER BY $1), count(*) GROUP BY $1::int", 23, ["1", "1"]),
            ("SELECT rank() OVER w, count(*) GROUP BY $1::int WINDOW w AS (ORDER BY $1)",
             23, ["1", "1"]),
            ("SELECT count(*) GROUP BY $1::int ORDER BY rank() OVER (ORDER BY $1)", 23, ["1"]),
            ("SELECT count(*) GROUP BY $1::int WINDOW unused AS (ORDER BY $1)", 23, ["1"]),
            ("SELECT rank() OVER (PARTITION BY $1) HAVING $1::int > 0", 23, ["1"]),
            ("SELECT rank() OVER (ORDER BY $1) LIMIT $1", 20, ["1"]),
            ("SELECT rank() OVER (ORDER BY $1::text) WINDOW unused AS (ORDER BY $1 + 1)", 23, ["1"]),
            ("SELECT rank() OVER (PARTITION BY $1 ORDER BY $1 + 1)", 23, ["1"]),
        ):
            for oids in ((), (0,)):
                response = cycle(peer, [parse(sql, oids), describe, bind((b"7",)), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, response)
                assert response[-1][0] == b"D", (sql, response)
                assert peer.data_row(response[-1][1]) == expected, (sql, response)
        sql = "SELECT rank() OVER (ORDER BY count(*)) FROM (VALUES (1), (2)) v(x)"
        response = cycle(peer, [parse(sql), bind(), execute])
        assert response[-1][0] == b"D" and peer.data_row(response[-1][1]) == ["1"], response
        sql = "SELECT rank() OVER (PARTITION BY $1 + 1 ORDER BY $1)"
        assert cycle(peer, [parse(sql)]) == [(b"E", "42883")], sql


def verify_window_key_evaluation_order(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, expected in (
            (
                "SELECT id, rank() OVER (PARTITION BY mod(nextval('window_key_seq'), 2) "
                "ORDER BY mod(nextval('window_key_seq'), 3)) "
                "FROM (VALUES (1), (2), (3)) v(id) ORDER BY id",
                [["1", "2"], ["2", "1"], ["3", "3"]],
            ),
            (
                "SELECT id, rank() OVER b, rank() OVER a FROM (VALUES (1), (2), (3)) v(id) "
                "WINDOW a AS (PARTITION BY mod(nextval('window_key_seq'), 2)), "
                "b AS (ORDER BY mod(nextval('window_key_seq'), 3)) ORDER BY id",
                [["1", "3", "1"], ["2", "2", "1"], ["3", "1", "1"]],
            ),
            (
                "SELECT id, mod(nextval('window_key_seq'), 2) AS p, "
                "mod(nextval('window_key_seq'), 3) AS o, "
                "rank() OVER (PARTITION BY mod(nextval('window_key_seq'), 2) "
                "ORDER BY mod(nextval('window_key_seq'), 3)) "
                "FROM (VALUES (1), (2), (3)) v(id) ORDER BY id",
                [["1", "1", "2", "3"], ["2", "1", "1", "2"], ["3", "1", "0", "1"]],
            ),
        ):
            peer.query("CREATE SEQUENCE window_key_seq")
            try:
                response = cycle(peer, [parse(sql), bind(), execute])
                assert [peer.data_row(body) for kind, body in response if kind == b"D"] == expected, (
                    sql, response
                )
                assert peer.query("SELECT currval('window_key_seq')") == [["6"]]
            finally:
                peer.query("DROP SEQUENCE window_key_seq")


def verify_grouping_target_references(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        describe = frame(b"D", b"S\0")
        for grouping in ("$1", "1", "key"):
            sql = (
                "SELECT $1 AS key, count(*) FROM (VALUES (1), (2)) AS v(x) "
                f"GROUP BY {grouping}"
            )
            for value in (b"hello", None):
                response = cycle(peer, [parse(sql), describe, bind((value,)), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!HI", 1, 25)), (sql, response)
                assert response[-1][0] == b"D", (sql, response)
                assert peer.data_row(response[-1][1]) == [value.decode() if value else None, "2"], (sql, response)
        sql = "SELECT count(*) FROM (VALUES (1)) AS v(x) WHERE false GROUP BY $1"
        assert cycle(peer, [parse(sql), bind((b"empty",)), execute]) == []
        sql = "SELECT $1, count(*) FROM (VALUES (1), (2)) AS v(x) GROUP BY $1, $1"
        response = cycle(peer, [parse(sql, (23,)), describe, bind((b"7",)), execute],
                         parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HI", 1, 23)), response
        assert response[-1][0] == b"D" and peer.data_row(response[-1][1]) == ["7", "2"], response
        for sql, value, oid, expected in (
            ("SELECT $1, count(*) GROUP BY $1, $1::integer", b"7", 25, [["7", "1"]]),
            (
                "SELECT x % $1 AS key, count(*) FROM (VALUES (1), (2), (3)) AS v(x) "
                "GROUP BY key HAVING x % $1 >= 0 ORDER BY 1",
                b"2", 23, [["0", "1"], ["1", "2"]],
            ),
        ):
            response = cycle(peer, [parse(sql), describe, bind((value,)), execute], parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, response)
            assert [peer.data_row(body) for kind, body in response if kind == b"D"] == expected, (sql, response)
        assert cycle(peer, [parse("SELECT count(*) AS key GROUP BY key")]) == [(b"E", "42803")]
        for sql in ("SELECT $1 GROUP BY $1::integer", "SELECT 1, $1 GROUP BY $1::integer"):
            assert cycle(peer, [parse(sql)]) == [(b"E", "42P08")], sql
        response = cycle(peer, [parse("SELECT $1::integer, $1 GROUP BY $1"), describe,
                                bind((b"7",)), execute], parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HI", 1, 23)), response
        assert response[-1][0] == b"D" and peer.data_row(response[-1][1]) == ["7", "7"], response
        sql = "SELECT min(x) + 0, $1::integer, $1 FROM (VALUES (1), (2)) AS v(x) GROUP BY $1"
        response = cycle(peer, [parse(sql), describe, bind((b"7",)), execute], parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HI", 1, 23)), (sql, response)
        assert response[-1][0] == b"D" and peer.data_row(response[-1][1]) == ["1", "7", "7"], response
        sql = "SELECT min(x) + 0, $1 FROM (VALUES (1), (2)) AS v(x) GROUP BY $1::integer"
        assert cycle(peer, [parse(sql)]) == [(b"E", "42P08")]
        sql = "SELECT min(x) + 0, $1::bigint, $1 FROM (VALUES (1), (2)) AS v(x) GROUP BY $1"
        value = struct.pack("!q", 2147483648)
        response = cycle(peer, [parse(sql), describe, bind((value,), (1,), (1,)), execute],
                         parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HI", 1, 20)), (sql, response)
        assert response[-1] == (b"D", struct.pack("!Hiiiqiq", 3, 4, 1, 8, 2147483648, 8, 2147483648)), response
        for grouping in ("key", "1", "x"):
            sql = (
                "SELECT x AS key, count(*) FROM (VALUES (1), (1), (2)) AS v(x) "
                f"GROUP BY {grouping} ORDER BY 1"
            )
            response = cycle(peer, [parse(sql), bind(), execute])
            assert response == [
                (b"D", struct.pack("!Hi1si1s", 2, 1, b"1", 1, b"2")),
                (b"D", struct.pack("!Hi1si1s", 2, 1, b"2", 1, b"1")),
            ], (sql, response)
        sql = "SELECT x AS y FROM (VALUES (1, 2)) AS v(x, y) GROUP BY y"
        assert cycle(peer, [parse(sql)]) == [(b"E", "42803")]
        sql = "SELECT x AS key, y AS key FROM (VALUES (1, 2)) AS v(x, y) GROUP BY key"
        assert cycle(peer, [parse(sql)]) == [(b"E", "42702")]
        assert cycle(peer, [parse("SELECT 1 GROUP BY 2")]) == [(b"E", "42P10")]
        for literal in ("1.0", "true", "B'1'", "X'F'", "NULL", "2147483648", "-2147483648"):
            sql = f"SELECT count(*) GROUP BY {literal}"
            assert cycle(peer, [parse(sql)], with_message=True) == [
                (b"E", "42601", "non-integer constant in GROUP BY"),
            ], sql
        assert cycle(peer, [parse("SELECT count(*) GROUP BY -1")]) == [(b"E", "42P10")]
        assert peer.query("SELECT count(*) GROUP BY 1::integer") == [["1"]]
        assert peer.query(
            "SELECT x + 1 AS key, v.x + 1 AS key FROM (VALUES (1), (1)) AS v(x) GROUP BY key"
        ) == [["2", "2"]]
        sql = "SELECT x + 1 AS key, x + 2 AS key FROM (VALUES (1)) AS v(x) GROUP BY key"
        assert cycle(peer, [parse(sql)]) == [(b"E", "42702")]
        row = (b"D", struct.pack("!Hi1si1s", 2, 1, b"1", 1, b"1"))
        for sql in (
            "SELECT x AS key, v.x AS key FROM (VALUES (1), (1)) AS v(x) GROUP BY key",
            "SELECT *, count(*) FROM (VALUES (1)) AS v(x) GROUP BY 1",
        ):
            response = cycle(peer, [parse(sql), bind(), execute])
            assert response == [row], (sql, response)
        assert peer.query(
            "SELECT v::text, count(*) FROM (VALUES (1), (1), (2)) AS v(x) GROUP BY v ORDER BY 1"
        ) == [["(1)", "2"], ["(2)", "1"]]
        assert peer.query(
            "SELECT (SELECT x), count(*) FROM (VALUES (1), (1), (2)) AS v(x) GROUP BY 1 ORDER BY 1"
        ) == [["1", "2"], ["2", "1"]]
        assert peer.query(
            "SELECT (SELECT x) + 1, count(*) FROM (VALUES (1), (1), (2)) AS v(x) "
            "GROUP BY (SELECT x) + 1 ORDER BY 1"
        ) == [["2", "2"], ["3", "1"]]
        peer.query("CREATE SEQUENCE grouping_key_probe")
        try:
            assert peer.query(
                "SELECT nextval('grouping_key_probe') AS key, count(*) "
                "FROM generate_series(1, 3) GROUP BY key "
                "HAVING nextval('grouping_key_probe') > 0 ORDER BY 1"
            ) == [["1", "1"], ["2", "1"], ["3", "1"]]
            assert peer.query("SELECT currval('grouping_key_probe')") == [["3"]]
        finally:
            peer.query("DROP SEQUENCE grouping_key_probe")


def verify_values_parameter_inference(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, oid, rows in (
            ("VALUES ($1)", 25, (b"7",)),
            ("VALUES ($1), ($1)", 25, (b"7", b"7")),
            ("VALUES ($1), (2)", 23, (b"7", b"2")),
            ("VALUES (2), ($1)", 23, (b"2", b"7")),
        ):
            response = cycle(peer, [parse(sql), describe, bind((b"7",)), execute],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, response)
            assert [body for kind, body in response if kind == b"D"] == [
                struct.pack("!Hi", 1, len(value)) + value for value in rows
            ], (sql, response)
        response = cycle(peer, [parse("VALUES ($1, 2), ('text', $1)")])
        assert response == [(b"E", "42P08")], response


def verify_set_operation_parameter_inference(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, oid, rows in (
            ("SELECT $1 UNION ALL SELECT 2", 23, (b"7", b"2")),
            ("SELECT 2 UNION ALL SELECT $1", 23, (b"2", b"7")),
            ("SELECT $1 UNION ALL SELECT $1", 25, (b"7", b"7")),
            ("SELECT $1 UNION SELECT 7", 23, (b"7",)),
            ("(SELECT $1 UNION ALL SELECT 2) UNION ALL SELECT 3", 23, (b"7", b"2", b"3")),
            ("(SELECT $1 ORDER BY $1) UNION ALL SELECT 'peer'::text", 25, (b"7", b"peer")),
            ("SELECT 'peer'::text UNION ALL (SELECT $1 AS value ORDER BY value)", 25, (b"peer", b"7")),
            ("WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT $1 FROM r WHERE n = 1) "
             "SELECT n FROM r", 23, (b"1", b"7")),
            ("WITH RECURSIVE r(n) AS (SELECT $1 UNION ALL SELECT n || 'x' FROM r WHERE n = '7') "
             "SELECT n FROM r", 25, (b"7", b"7x")),
        ):
            response = cycle(peer, [parse(sql), describe, bind((b"7",)), execute],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HI", 1, oid)), (sql, response)
            assert [body for kind, body in response if kind == b"D"] == [
                struct.pack("!Hi", 1, len(value)) + value for value in rows
            ], (sql, response)
        response = cycle(peer, [parse("SELECT $1, 2 UNION ALL SELECT 'x', $1")])
        assert response == [(b"E", "42P08")], response
        for sort in ("$1", "value", "1"):
            response = cycle(peer, [parse(f"(SELECT $1 AS value ORDER BY {sort}) UNION ALL SELECT 2")])
            assert response == [(b"E", "42804")], (sort, response)
        response = cycle(peer, [parse(
            "WITH RECURSIVE r(n) AS (SELECT $1 UNION ALL SELECT 2 FROM r WHERE false) "
            "SELECT n FROM r"
        )])
        assert response == [(b"E", "42804")], response


def verify_limit_parameter_inference(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql in (
            "SELECT n FROM (VALUES (2), (1)) AS rows(n) ORDER BY n LIMIT $1",
            "SELECT 1 UNION ALL SELECT 2 LIMIT $1",
            "VALUES (1), (2) LIMIT $1",
            "VALUES (1), (2) LIMIT ($1)",
            "VALUES (1), (2) FETCH FIRST $1 ROWS ONLY",
            "VALUES (1), (2) FETCH FIRST ($1::bigint) ROWS ONLY",
        ):
            for value, rows in ((b"1", (b"1",)), (b"0", ()), (None, (b"1", b"2"))):
                response = cycle(peer, [parse(sql), describe, bind((value,)), execute],
                                 parameter_description=True)
                assert response[0] == (b"t", struct.pack("!HI", 1, 20)), (sql, response)
                assert [body for kind, body in response if kind == b"D"] == [
                    struct.pack("!Hi1s", 1, 1, row) for row in rows
                ], (sql, value, response)
        assert cycle(peer, [parse("SELECT 1 LIMIT $1"), bind((b"-1",)), execute]) == [(b"E", "2201W")]
        assert cycle(peer, [parse("SELECT $1 LIMIT $1")]) == [(b"E", "42P08")]
        assert cycle(peer, [parse("SELECT 1 LIMIT $1", (25,))]) == [(b"E", "42804")]
        assert cycle(peer, [parse("SELECT 1 LIMIT $1", (23,)), bind((b"1",)), execute]) == [
            (b"D", struct.pack("!Hi1s", 1, 1, b"1"))
        ]
        for oid, count, expected in ((1700, b"2.5", 3), (700, b"2.5", 2),
                                     (701, b"1.7", 2), (26, b"2", 2)):
            response = cycle(peer, [
                parse("VALUES (1), (2), (3) FETCH FIRST $1 ROWS ONLY", (oid,)),
                describe, bind((count,)), execute
            ], parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HI", 1, oid)), response
            assert [body for kind, body in response if kind == b"D"] == [
                struct.pack("!Hi1s", 1, 1, str(value).encode())
                for value in range(1, expected + 1)
            ], response
        assert cycle(peer, [
            parse("SELECT 1 WHERE EXISTS (SELECT 1 LIMIT $1)"), bind((b"0",)), execute
        ]) == []
        assert cycle(peer, [
            parse("VALUES (1), (2) FETCH NEXT $1 ROW ONLY"),
            bind((struct.pack("!q", 1),), (1,), (1,)), execute
        ]) == [(b"D", struct.pack("!Hii", 1, 4, 1))]
        assert cycle(peer, [
            parse("SELECT 1 FETCH FIRST $1 ROWS ONLY"), bind((b"-1",)), execute
        ]) == [(b"E", "2201W")]
        assert cycle(peer, [parse("SELECT 1 LIMIT 1 FETCH FIRST ROW ONLY")]) == [(b"E", "42601")]
        assert cycle(peer, [parse("SELECT 1 LIMIT ALL FETCH FIRST ROW ONLY")]) == [(b"E", "42601")]
        assert cycle(peer, [parse("SELECT 1 FETCH FIRST $1::bigint ROWS ONLY")]) == [(b"E", "42601")]
        for count in ("n", "(SELECT r.n)"):
            query = f"SELECT n FROM (VALUES (1)) AS r(n) LIMIT {count}"
            assert cycle(peer, [parse(query)]) == [(b"E", "42P10")], query
        for count, state in (("count(*)", "42803"), ("row_number() OVER ()", "42P20"),
                             ("generate_series(1, 2)", "0A000")):
            query = f"SELECT 1 LIMIT {count}"
            assert cycle(peer, [parse(query)]) == [(b"E", state)], query
        assert peer.query("SELECT 1 LIMIT (SELECT count(*) FROM generate_series(1, 2))") == [["1"]]
        assert peer.query("SELECT 1 LIMIT (SELECT row_number() OVER ())") == [["1"]]
        assert cycle(peer, [
            parse("SELECT n FROM (VALUES ('text'::text)) AS r(n) LIMIT n")
        ]) == [(b"E", "42804")]
        for source in ("SELECT 10", "VALUES (10), (20)",
                       "SELECT 20 UNION ALL SELECT 10 ORDER BY 1"):
            query = (f"SELECT n, ({source} LIMIT r.n) "
                     "FROM (VALUES (0), (1)) AS r(n) ORDER BY n")
            assert peer.query(query) == [["0", None], ["1", "10"]], query
        assert peer.query(
            "SELECT n, (SELECT 10 LIMIT (SELECT r.n)) "
            "FROM (VALUES ('a', 0), ('b', 1)) AS r(label, n) GROUP BY n ORDER BY n"
        ) == [["0", None], ["1", "10"]]
        assert peer.query("VALUES (1), (2) FETCH FIRST ROW ONLY") == [["1"]]
        assert peer.query("VALUES (1), (2) FETCH FIRST '1' ROW ONLY") == [["1"]]
        assert peer.query("VALUES (1), (2) FETCH FIRST NULL ROWS ONLY") == [["1"], ["2"]]
        assert peer.query("VALUES (1), (2), (3) FETCH FIRST (1 + 1) ROWS ONLY") == [["1"], ["2"]]
        assert peer.query("VALUES (1), (2), (3) LIMIT 1 + 1 OFFSET 2 - 1") == [["2"], ["3"]]
        assert peer.query("VALUES (1), (2), (3) FETCH FIRST +1.5 ROWS ONLY") == [["1"], ["2"]]
        arithmetic = cycle(peer, [
            parse("VALUES (1), (2), (3) LIMIT $1 + 1"),
            describe, bind((b"1",)), execute
        ], parameter_description=True)
        assert arithmetic[0] == (b"t", struct.pack("!HI", 1, 23)), arithmetic
        assert [body for kind, body in arithmetic if kind == b"D"] == [
            struct.pack("!Hi1s", 1, 1, row) for row in (b"1", b"2")
        ], arithmetic
        assert peer.query(
            "VALUES (1), (2) FETCH FIRST (SELECT 1 FROM pg_class WHERE oid = 1259) ROW ONLY"
        ) == [["1"]]
        assert peer.query(
            "SELECT n FROM (VALUES (2), (1)) AS r(n) ORDER BY n "
            "FETCH FIRST (SELECT 1 FROM pg_class WHERE oid = 1259) ROW ONLY"
        ) == [["1"]]
        union = ("SELECT 2 AS n UNION ALL SELECT 1 ORDER BY n "
                 "FETCH FIRST (SELECT $1::bigint FROM pg_class WHERE oid = 1259) ROW ONLY")
        response = cycle(peer, [parse(union), describe,
                                bind((struct.pack("!q", 1),), (1,), (1,)), execute],
                         parameter_description=True)
        assert [item for item in response if item[0] in (b"t", b"D", b"E")] == [
            (b"t", struct.pack("!HI", 1, 20)), (b"D", struct.pack("!Hii", 1, 4, 1))
        ], response
        assert cycle(peer, [
            parse("VALUES (1), (2) FETCH FIRST (VALUES (1), (2)) ROW ONLY"), bind(), execute
        ]) == [(b"E", "21000")]


def verify_inlined_from_routine_portal(port):
    with contextlib.closing(RawConnection(port, "inline-reader")) as reader, \
            contextlib.closing(RawConnection(port, "inline-writer")) as writer:
        writer.query("CREATE TABLE wire_inline_rows (id integer)")
        writer.query("INSERT INTO wire_inline_rows VALUES (1), (2), (3)")
        statement, portal = b"inline_statement", b"inline_portal"
        execute = frame(b"E", portal + b"\0" + struct.pack("!I", 1))

        def replace(offset):
            writer.query(
                "CREATE OR REPLACE FUNCTION wire_inline_rows_fn() RETURNS SETOF integer "
                f"LANGUAGE SQL STABLE AS 'SELECT id + {offset} FROM wire_inline_rows'"
            )

        def data_row(value):
            return (b"D", struct.pack("!Hii", 1, 4, value))

        query = "SELECT n FROM wire_inline_rows_fn() AS r(n) ORDER BY n"
        bind_portal = bind(statement=statement, portal=portal, results=(1,))
        try:
            replace(10)
            reader.query("BEGIN")
            assert cycle(reader, [parse(query, name=statement), bind_portal]) == []
            replace(20)
            assert cycle(reader, [execute]) == [data_row(11)]
            replace(30)
            assert cycle(reader, [execute]) == [data_row(12)]
            reader.query("COMMIT")
            assert cycle(reader, [bind_portal, execute]) == [data_row(31)]
        finally:
            reader.query("ROLLBACK")
            writer.query("DROP FUNCTION IF EXISTS wire_inline_rows_fn()")
            writer.query("DROP TABLE wire_inline_rows")


def verify_from_routine_materialization_boundary(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE TABLE wire_routine_rows (id integer)")
        peer.query("INSERT INTO wire_routine_rows VALUES (1), (0)")
        peer.query("CREATE TABLE wire_routine_right (id integer, value integer)")
        peer.query("INSERT INTO wire_routine_right VALUES (1, 20), (0, 10), (2, 30)")
        try:
            peer.query(
                "CREATE FUNCTION wire_inline_routine() RETURNS SETOF integer "
                "LANGUAGE SQL STABLE AS 'SELECT 10 / id FROM wire_routine_rows'"
            )
            query = "SELECT n FROM wire_inline_routine() AS source(n) LIMIT 1"
            assert cycle(peer, [parse(query), bind((), results=(1,)), execute]) == [
                (b"D", struct.pack("!Hii", 1, 4, 10))
            ]
            assert peer.query("WITH wire_routine_rows(id) AS (VALUES (2)) " + query) == [["10"]]
            assert peer.query("SELECT count(*) FROM wire_inline_routine()") == [["2"]]
            assert peer.query("SELECT 1 FROM wire_inline_routine()") == [["1"], ["1"]]
            assert peer.query("EXPLAIN (ANALYZE) SELECT count(*) FROM wire_inline_routine()")
            for needed in ("SELECT count(n) FROM wire_inline_routine() AS r(n)",
                           "SELECT count(*) FROM wire_inline_routine() AS r(n) WHERE n > 0"):
                assert cycle(peer, [parse(needed), bind(), execute]) == [(b"E", "22012")], needed
            peer.query("CREATE VIEW wire_inlined_routine_view AS " + query)
            try:
                assert peer.query("SELECT * FROM wire_inlined_routine_view") == [["10"]]
                definition = peer.query(
                    "SELECT pg_get_viewdef('wire_inlined_routine_view'::regclass)"
                )[0][0]
                assert "wire_inline_routine" in definition, definition
                assert peer.query(definition) == [["10"]]
                try:
                    peer.query("DROP FUNCTION wire_inline_routine()")
                except WireError as error:
                    assert error.sqlstate == "2BP01", error
                else:
                    raise AssertionError("DROP FUNCTION ignored the stored view dependency")
            finally:
                peer.query("DROP VIEW wire_inlined_routine_view")
            peer.query(
                "CREATE FUNCTION wire_inline_args(a integer, b integer DEFAULT 4) RETURNS SETOF integer "
                "LANGUAGE SQL STABLE AS 'SELECT 10 / id + 10 * a + b FROM wire_routine_rows'"
            )
            assert peer.query("SELECT * FROM wire_inline_args(2) LIMIT 1") == [["34"]]
            peer.query(
                "DO $$ DECLARE a integer := 99; result integer; BEGIN "
                "SELECT n INTO result FROM wire_inline_args(2) AS r(n) LIMIT 1; "
                "IF result <> 34 THEN RAISE EXCEPTION 'SQL formal was shadowed'; END IF; END $$"
            )
            query = "SELECT * FROM wire_inline_args(b => $1, a => $2) LIMIT 1"
            assert cycle(peer, [parse(query)]) == []
            for arguments, expected in (((b"3", b"2"), 33), ((b"2", b"3"), 42)):
                assert cycle(peer, [bind(arguments, results=(1,)), execute]) == [
                    (b"D", struct.pack("!Hii", 1, 4, expected))
                ]
            assert peer.query(
                "SELECT a, n FROM (VALUES (2), (3)) AS args(a) "
                "CROSS JOIN LATERAL wire_inline_args(a) AS r(n) LIMIT 1"
            ) == [["2", "34"]]
            assert peer.query(
                "SELECT a, (SELECT n FROM wire_inline_args(a) AS r(n) LIMIT 1) "
                "FROM (VALUES (2), (3)) AS args(a) ORDER BY a"
            ) == [["2", "34"], ["3", "44"]]
            peer.query(
                "CREATE FUNCTION wire_inline_filter(a integer) RETURNS SETOF integer "
                "LANGUAGE SQL STABLE AS 'SELECT id FROM wire_routine_rows WHERE id = a'"
            )
            sum_query = "SELECT sum(n) FROM wire_inline_filter(1) AS r(n)"
            assert peer.query(sum_query) == [["1"]]
            explain = peer.query("EXPLAIN (COSTS OFF) " + sum_query)
            assert any("wire_routine_rows" in row[0] for row in explain), explain
            assert not any("Subquery Scan" in row[0] for row in explain), explain
            sum_error = "SELECT sum(n) FROM wire_inline_routine() AS r(n)"
            assert peer.query(sum_error + " LIMIT 0") == []
            assert cycle(peer, [parse(sum_error), bind(), execute]) == [(b"E", "22012")]
            assert peer.query(
                "SELECT a, n FROM (VALUES (0), (1), (2)) AS args(a) "
                "LEFT JOIN LATERAL wire_inline_filter(a) AS r(n) ON true ORDER BY a"
            ) == [["0", "0"], ["1", "1"], ["2", None]]
            peer.query(
                "CREATE FUNCTION wire_inline_window(delta integer, skip_count bigint, max_count bigint) "
                "RETURNS SETOF integer LANGUAGE SQL STABLE AS "
                "'SELECT id + delta FROM wire_routine_rows ORDER BY id DESC "
                "OFFSET skip_count LIMIT max_count'"
            )
            window_query = "SELECT * FROM wire_inline_window($2, $1, 1)"
            assert cycle(peer, [parse(window_query), bind((b"1", b"2"), results=(1,)), execute]) == [
                (b"D", struct.pack("!Hii", 1, 4, 2))
            ]
            explain = peer.query("EXPLAIN (COSTS OFF) SELECT * FROM wire_inline_window(2, 1, 1)")
            assert any("wire_routine_rows" in row[0] for row in explain), explain
            assert peer.query(
                "SELECT a, n FROM (VALUES (0), (1), (2)) AS args(a) "
                "LEFT JOIN LATERAL wire_inline_window(3, a, 1) AS r(n) ON true ORDER BY a"
            ) == [["0", "4"], ["1", "3"], ["2", None]]
            peer.query(
                "CREATE FUNCTION wire_inline_order_key() RETURNS SETOF integer LANGUAGE SQL STABLE "
                "AS 'SELECT 10 / id FROM wire_routine_rows ORDER BY 1 LIMIT 1'"
            )
            assert cycle(peer, [
                parse("SELECT count(*) FROM wire_inline_order_key()"), bind(), execute
            ]) == [(b"E", "22012")]
            peer.query(
                "CREATE FUNCTION wire_inline_join(minimum integer) RETURNS SETOF integer "
                "LANGUAGE SQL STABLE AS 'SELECT l.id + r.value FROM wire_routine_rows l "
                "JOIN wire_routine_right r ON l.id = r.id AND r.value >= minimum'"
            )
            join_query = "SELECT n FROM wire_inline_join(15) AS r(n)"
            assert peer.query(join_query) == [["21"]]
            explain = peer.query("EXPLAIN (COSTS OFF) " + join_query)
            for name in ("wire_routine_rows", "wire_routine_right"):
                assert any(name in row[0] for row in explain), explain
            assert peer.query(
                "SELECT minimum, n FROM (VALUES (5), (15), (30)) AS arg(minimum) "
                "LEFT JOIN LATERAL wire_inline_join(minimum) AS r(n) ON true ORDER BY minimum, n"
            ) == [["5", "10"], ["5", "21"], ["15", "21"], ["30", None]]
            peer.query(
                "CREATE FUNCTION wire_inline_group(delta integer, divisor integer) RETURNS SETOF bigint "
                "LANGUAGE SQL STABLE AS 'SELECT sum(id + delta) FROM wire_routine_rows "
                "GROUP BY id % divisor'"
            )
            peer.query(
                "CREATE FUNCTION wire_inline_distinct(divisor integer) RETURNS SETOF integer "
                "LANGUAGE SQL STABLE AS 'SELECT DISTINCT id % divisor FROM wire_routine_rows'"
            )
            assert peer.query("SELECT n FROM wire_inline_group(3, 2) AS r(n) ORDER BY n") == [["3"], ["4"]]
            assert peer.query(
                "SELECT d, (SELECT count(*) FROM wire_inline_group(3, d)) "
                "FROM (VALUES (1), (2)) AS args(d) ORDER BY d"
            ) == [["1", "1"], ["2", "2"]]
            assert peer.query("SELECT count(*) FROM wire_inline_distinct(2)") == [["2"]]
            peer.query(
                "CREATE FUNCTION wire_inline_having(divisor integer, threshold integer) RETURNS SETOF integer "
                "LANGUAGE SQL STABLE AS 'SELECT id % divisor FROM wire_routine_rows GROUP BY id % divisor "
                "HAVING threshold > 0 AND count(*) >= threshold'"
            )
            query = "SELECT n FROM wire_inline_having($2, $1) AS r(n) ORDER BY n"
            for arguments, expected in (((b"1", b"2"), (0, 1)), ((b"2", b"1"), (0,)),
                                        ((b"0", b"2"), ())):
                assert cycle(peer, [parse(query), bind(arguments, results=(1,)), execute]) == [
                    (b"D", struct.pack("!Hii", 1, 4, n)) for n in expected
                ]
            assert peer.query(
                "SELECT t, (SELECT count(*) FROM wire_inline_having(1, t)) "
                "FROM (VALUES (0), (1), (3)) AS args(t) ORDER BY t"
            ) == [["0", "0"], ["1", "1"], ["3", "0"]]
            for source in ("wire_inline_group(3, 2)", "wire_inline_distinct(2)", "wire_inline_having(2, 1)"):
                explain = peer.query("EXPLAIN (COSTS OFF) SELECT count(*) FROM " + source)
                assert any("wire_routine_rows" in row[0] for row in explain), explain
            peer.query("CREATE SEQUENCE wire_inline_arg_seq")
            assert cycle(peer, [
                parse("SELECT * FROM wire_inline_args(nextval('wire_inline_arg_seq')::integer) LIMIT 1"),
                bind(), execute
            ]) == [(b"E", "22012")]
            assert peer.query("SELECT currval('wire_inline_arg_seq')") == [["1"]]
            for modifier in ("STABLE STRICT", "VOLATILE"):
                peer.query(
                    "CREATE OR REPLACE FUNCTION wire_bounded_routine(n integer) RETURNS SETOF integer "
                    f"LANGUAGE SQL {modifier} AS 'SELECT 10 / id + n FROM wire_routine_rows'"
                )
                query = "SELECT * FROM wire_bounded_routine(1) LIMIT 1"
                assert cycle(peer, [parse(query), bind(), execute]) == [(b"E", "22012")], modifier
                assert peer.query(query.replace("LIMIT 1", "LIMIT 0")) == []
                if modifier == "STABLE STRICT":
                    assert peer.query("SELECT * FROM wire_bounded_routine(NULL::integer)") == []
        finally:
            peer.query("DROP SEQUENCE IF EXISTS wire_inline_arg_seq")
            peer.query("DROP FUNCTION IF EXISTS wire_inline_having(integer, integer)")
            peer.query("DROP FUNCTION IF EXISTS wire_inline_distinct(integer)")
            peer.query("DROP FUNCTION IF EXISTS wire_inline_group(integer, integer)")
            peer.query("DROP FUNCTION IF EXISTS wire_inline_join(integer)")
            peer.query("DROP FUNCTION IF EXISTS wire_inline_order_key()")
            peer.query("DROP FUNCTION IF EXISTS wire_inline_window(integer, bigint, bigint)")
            peer.query("DROP FUNCTION IF EXISTS wire_inline_filter(integer)")
            peer.query("DROP FUNCTION IF EXISTS wire_inline_args(integer, integer)")
            peer.query("DROP FUNCTION IF EXISTS wire_inline_routine()")
            peer.query("DROP FUNCTION IF EXISTS wire_bounded_routine(integer)")
            peer.query("DROP TABLE wire_routine_rows")
            peer.query("DROP TABLE wire_routine_right")


def verify_named_aggregate_shadowing(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query(
            "CREATE FUNCTION public.string_agg(value text, delimiter text) RETURNS text RETURN 'stored'::text"
        )
        try:
            peer.query("SET search_path=pg_catalog,public")
            named = "string_agg(delimiter => '|'::text, value => 'x'::text)"
            for name in (named, "pg_catalog." + named):
                result = cycle(peer, [parse(f"SELECT {name}"), bind(), execute], with_message=True)
                assert result == [(b"E", "0A000", "aggregates cannot use named arguments")], result
            assert peer.query("SELECT public." + named) == [["stored"]]
            assert peer.query(f"SELECT {named} OVER ()") == [["x"]]
            assert peer.query(
                "SELECT pg_catalog.string_agg(delimiter => '|', value => v) OVER (ORDER BY v) "
                "FROM (VALUES ('x'),('y')) AS src(v) ORDER BY v"
            ) == [["x"], ["x|y"]]
            result = cycle(peer, [
                parse("SELECT string_agg(delimiter => $1, value => 'x'::text) OVER ()"),
                frame(b"D", b"S\0"), bind([b"|"], [1], [1]), execute,
            ], parameter_description=True)
            assert (b"t", struct.pack("!HI", 1, 25)) in result, result
            assert (b"D", struct.pack("!Hi", 1, 1) + b"x") in result, result
            for value, expected_state in (("'x'::text", "42804"), ("1", "42804"), ("missing_column", "42703")):
                for over in ("", " OVER ()"):
                    result = cycle(peer, [
                        parse(f"SELECT string_agg(delimiter => '|', value => {value}) FILTER (WHERE 1){over}"),
                        bind(), execute,
                    ])
                    assert result == [(b"E", expected_state)], result
            result = cycle(peer, [
                parse("SELECT string_agg(delimiter => $1, value => 'x'::text) FILTER (WHERE $2) OVER ()"),
                frame(b"D", b"S\0"), bind([b"|", b"\x00"], [1, 1], [1]), execute,
            ], parameter_description=True)
            assert (b"t", struct.pack("!HII", 2, 25, 16)) in result, result
            assert (b"D", struct.pack("!Hi", 1, -1)) in result, result
            for name in ("string_agg", "pg_catalog.string_agg"):
                for arguments, signature in (
                    ("delimiter => '|'::text, value => 1::integer", "delimiter => text, value => integer"),
                    ("'x'::text, bad => '|'", "text, bad => unknown"),
                ):
                    result = cycle(peer, [
                        parse(f"SELECT {name}({arguments})"), bind(), execute,
                    ], with_message=True)
                    assert result == [(b"E", "42883", f"function {name}({signature}) does not exist")], result
            peer.query(
                "CREATE VIEW public.wire_named_window AS "
                "SELECT v, string_agg(delimiter => '|', value => v) OVER (ORDER BY v) AS result "
                "FROM (VALUES ('x'),('y')) AS src(v)"
            )
            peer.query("SET search_path=public,pg_catalog")
            assert peer.query("SELECT " + named) == [["stored"]]
            assert cycle(peer, [parse(f"SELECT {named} OVER ()"), bind(), execute]) == [(b"E", "42809")]
            expected = [["x", "x"], ["y", "x|y"]]
            assert peer.query("SELECT * FROM wire_named_window ORDER BY v") == expected
            [[sql]] = peer.query("SELECT pg_get_viewdef('wire_named_window'::regclass)")
            assert "pg_catalog.string_agg(delimiter =>" in sql and ", value =>" in sql, sql
            assert peer.query(f"SELECT * FROM ({sql.rstrip().removesuffix(';')}) AS replay ORDER BY v") == expected
        finally:
            peer.query("RESET search_path")
            peer.query("DROP VIEW IF EXISTS public.wire_named_window")
            peer.query("DROP FUNCTION public.string_agg(text,text)")


def verify_named_stored_routine_diagnostics(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for type_name in ("integer", "boolean"):
            peer.query(f"CREATE FUNCTION public.wire_named_lookup(arg {type_name}) RETURNS integer RETURN 1")
        try:
            for arguments, state, message in (
                ("arg => '1'", "42725", "public.wire_named_lookup(arg => unknown) is not unique"),
                ("wrong => 1", "42883", "public.wire_named_lookup(wrong => integer) does not exist"),
            ):
                result = cycle(peer, [
                    parse(f"SELECT public.wire_named_lookup({arguments})"), bind(), execute,
                ], with_message=True)
                assert result == [(b"E", state, f"function {message}")], result
        finally:
            for type_name in ("integer", "boolean"):
                peer.query(f"DROP FUNCTION public.wire_named_lookup({type_name})")


def verify_qualified_routine_lookup_diagnostics(peers):
    cases = (
        ("SELECT absent_p12.lower('X'::text)", "3F000", 'schema "absent_p12" does not exist'),
        ("SELECT * FROM absent_p12.generate_series(1,2)", "3F000",
         'schema "absent_p12" does not exist'),
        ("SELECT absent_p12.lower(no_such_column)", "42703", 'column "no_such_column" does not exist'),
        ("SELECT * FROM absent_p12.generate_series(no_such_column,2)", "42703",
         'column "no_such_column" does not exist'),
        ("SELECT public.lower('X'::text)", "42883", "function public.lower(text) does not exist"),
        ("SELECT * FROM public.generate_series(1,2)", "42883",
         "function public.generate_series(integer, integer) does not exist"),
        ("SELECT public.lower(value => 'X'::text)", "42883",
         "function public.lower(value => text) does not exist"),
        ("SELECT pg_toast.abs(1)", "42883", "function pg_toast.abs(integer) does not exist"),
        ("SELECT absent_p12.lower(no_such_column) FILTER (WHERE missing_filter)", "42703",
         'column "no_such_column" does not exist'),
        ("SELECT absent_p12.lower(value => 'X', 'Y') FILTER (WHERE missing_filter)", "42703",
         'column "missing_filter" does not exist'),
        ("SELECT absent_p12.lower(value => 'X', 'Y') FILTER (WHERE true)", "42601",
         "positional argument cannot follow named argument"),
        ("SELECT absent_p12.lower('X') FILTER (WHERE true)", "3F000",
         'schema "absent_p12" does not exist'),
    )
    for peer in peers:
        for sql, state, message in cases:
            assert cycle(peer, [parse(sql)], with_message=True) == [(b"E", state, message)], sql
            try:
                peer.query(sql)
            except WireError as error:
                assert (error.fields["C"], error.fields["M"]) == (state, message), (sql, error.fields)
            else:
                raise AssertionError(sql)
        assert cycle(peer, [parse("SELECT absent_p12.lower($1)")]) == [(b"E", "3F000")]
        assert cycle(peer, [parse("SELECT public.lower($1)")], with_message=True) == [
            (b"E", "42883", "function public.lower(unknown) does not exist")
        ]
        assert cycle(peer, [parse("SELECT public.lower($1)", (25,))], with_message=True) == [
            (b"E", "42883", "function public.lower(text) does not exist")
        ]
        assert cycle(peer, [parse("SELECT public.lower($1) FILTER (WHERE $1::integer=1)")],
                     with_message=True) == [(b"E", "42883", "function public.lower(unknown) does not exist")]


def verify_aggregate_filter_lookup_order(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query("""
            SELECT g, mode() WITHIN GROUP (ORDER BY v),
                   mode() WITHIN GROUP (ORDER BY v DESC) FILTER (WHERE v IS NOT NULL)
              FROM (VALUES (1, 2), (1, 1), (1, 2), (1, 1), (1, NULL), (2, NULL)) s(g,v)
             GROUP BY g ORDER BY g
        """) == [["1", "1", "2"], ["2", None, None]]
        assert peer.query("""
            SELECT mode() WITHIN GROUP (ORDER BY v)
              FROM (VALUES ('a'::text), ('b'), ('b')) s(v)
        """) == [["b"]]
        peer.query("""
            CREATE VIEW within_group_mode_view AS
            SELECT mode() WITHIN GROUP (ORDER BY v DESC) AS winner
              FROM (VALUES (1), (2)) s(v)
        """)
        try:
            assert peer.query("SELECT winner FROM within_group_mode_view") == [["2"]]
            [[definition]] = peer.query("SELECT pg_get_viewdef('within_group_mode_view'::regclass)")
            assert peer.query(definition) == [["2"]], definition
        finally:
            peer.query("DROP VIEW within_group_mode_view")
        peer.query("CREATE TABLE within_group_mode_indexed(v integer)")
        try:
            peer.query("INSERT INTO within_group_mode_indexed VALUES (1),(2),(2),(NULL)")
            peer.query("CREATE INDEX within_group_mode_v_idx ON within_group_mode_indexed(v)")
            assert peer.query("""
                SELECT mode() WITHIN GROUP (ORDER BY v)
                  FROM within_group_mode_indexed
            """) == [["2"]]
        finally:
            peer.query("DROP TABLE within_group_mode_indexed")
        assert peer.query("""
            SELECT percentile_disc(0) WITHIN GROUP (ORDER BY v),
                   percentile_disc(1) WITHIN GROUP (ORDER BY v),
                   percentile_disc(0.5) WITHIN GROUP (ORDER BY v DESC)
              FROM (VALUES (7), (2), (3), (NULL)) s(v)
        """) == [["2", "7", "3"]]
        assert peer.query("""
            SELECT percentile_disc(f) WITHIN GROUP (ORDER BY v)
              FROM (VALUES (0, 0.25::float8, 1), (0, 0.25::float8, 2),
                           (0, 0.75::float8, 3), (0, 0.75::float8, 4)) s(unused,f,v)
             GROUP BY f ORDER BY f
        """) == [["1"], ["4"]]
        assert peer.query("""
            SELECT (SELECT percentile_disc(f) WITHIN GROUP (ORDER BY v))
              FROM (VALUES (0, 0.75::float8, 1), (0, 0.75::float8, 2)) s(unused,f,v)
             GROUP BY f
        """) == [["2"]]
        assert peer.query("""
            SELECT percentile_disc((a+b)::float8) WITHIN GROUP (ORDER BY v)
              FROM (VALUES (0, 1, 1), (1, 0, 2)) s(a,b,v)
             GROUP BY (a+b)
        """) == [["2"]]
        assert peer.query("""
            SELECT percentile_disc((WITH c AS (SELECT 0.5 AS f) SELECT f FROM c))
                   WITHIN GROUP (ORDER BY v)
              FROM (VALUES (7), (2), (3)) s(v)
        """) == [["3"]]
        for expression in (
            "percentile_disc((SELECT f FROM c)) WITHIN GROUP (ORDER BY o.x)",
            "percentile_disc(0.5) WITHIN GROUP (ORDER BY o.x * (SELECT f FROM c))",
            "sum(o.x * (SELECT f FROM c))",
        ):
            sql = f"SELECT (WITH c AS (SELECT 0.5 AS f) SELECT {expression}) FROM (VALUES (1),(2)) o(x)"
            assert cycle(peer, [parse(sql)], with_message=True, error_fields=("D",)) == [
                (b"E", "0A000", "outer-level aggregate cannot use a nested CTE",
                 'CTE "c" is below the aggregate\'s semantic level.')
            ], sql
        assert cycle(peer, [parse("""
            SELECT percentile_disc(f) WITHIN GROUP (ORDER BY v)
              FROM (VALUES (0.25::float8, 1), (0.75::float8, 2)) s(f,v)
        """)], error_fields=("D",)) == [
            (b"E", "42803", "Direct arguments of an ordered-set aggregate must use only grouped columns.")
        ]
        assert cycle(peer, [parse("""
            SELECT percentile_disc(generate_series(1,2)::float8) WITHIN GROUP (ORDER BY 1)
        """)], with_message=True, error_fields=("H",)) == [
            (b"E", "0A000", "aggregate function calls cannot contain set-returning function calls",
             "You might be able to move the set-returning function into a LATERAL FROM item.")
        ]
        assert cycle(peer, [parse("""
            SELECT percentile_disc(1.5) WITHIN GROUP (ORDER BY v)
              FROM (VALUES (1)) s(v) WHERE false
        """), bind(), execute], with_message=True) == [
            (b"E", "22003", "percentile value 1.5 is not between 0 and 1")
        ]
        percentile = "SELECT percentile_disc($1) WITHIN GROUP (ORDER BY v) FROM (VALUES (1),(2)) s(v)"
        described = cycle(peer, [parse(percentile), frame(b"D", b"S\0")], parameter_description=True)
        assert described[0] == (b"t", struct.pack("!HI", 1, 701)), described
        assert cycle(peer, [bind((struct.pack("!d", 0.75),), (1,), (1,)), execute]) == [
            (b"D", struct.pack("!Hii", 1, 4, 2))
        ]
        peer.query("""
            CREATE VIEW within_group_percentile_view AS
            SELECT percentile_disc(f) WITHIN GROUP (ORDER BY v) AS result
              FROM (VALUES (0, 0.75::float8, 1), (0, 0.75::float8, 2)) s(unused,f,v)
             GROUP BY f
        """)
        try:
            assert peer.query("SELECT result FROM within_group_percentile_view") == [["2"]]
            [[definition]] = peer.query("SELECT pg_get_viewdef('within_group_percentile_view'::regclass)")
            assert peer.query(definition) == [["2"]], definition
        finally:
            peer.query("DROP VIEW within_group_percentile_view")
        assert peer.query("""
            SELECT percentile_cont(0) WITHIN GROUP (ORDER BY v),
                   percentile_cont(0.25) WITHIN GROUP (ORDER BY v),
                   percentile_cont(0.25) WITHIN GROUP (ORDER BY v DESC),
                   percentile_cont(1) WITHIN GROUP (ORDER BY v)
              FROM (VALUES (7), (2), (3), (NULL)) s(v)
        """) == [["2", "2.5", "5", "7"]]
        assert peer.query("""
            SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v)
              FROM (VALUES ('1 day'::interval), ('3 days'::interval), (NULL)) s(v)
        """) == [["2 days"]]
        assert peer.query("""
            SELECT percentile_cont(f) WITHIN GROUP (ORDER BY v)
              FROM (VALUES (0, 0.25::float8, 0), (0, 0.25::float8, 8),
                           (0, 0.75::float8, 0), (0, 0.75::float8, 8)) s(unused,f,v)
             GROUP BY f ORDER BY f
        """) == [["2"], ["6"]]
        assert peer.query("""
            SELECT percentile_cont(NULL::float8) WITHIN GROUP (ORDER BY v),
                   percentile_cont(0.5) WITHIN GROUP (ORDER BY v)
              FROM (VALUES (NULL::float8)) s(v)
        """) == [[None, None]]
        assert peer.query("""
            SELECT percentile_disc('[0:1][3:4]={{0.75,NULL},{0,0.5}}'::float8[])
                     WITHIN GROUP (ORDER BY v),
                   percentile_cont('[0:1][3:4]={{0.75,NULL},{0,0.5}}'::float8[])
                     WITHIN GROUP (ORDER BY v)
              FROM (VALUES (7), (2), (3), (NULL)) s(v)
        """) == [["[0:1][3:4]={{7,NULL},{2,3}}", "[0:1][3:4]={{5,NULL},{2,3}}"]]
        assert peer.query("""
            SELECT percentile_cont(ARRAY[0.25,0.125,0,1]::float8[]) WITHIN GROUP (ORDER BY v),
                   percentile_cont(ARRAY[NULL,NULL]::float8[]) WITHIN GROUP (ORDER BY v),
                   percentile_disc(ARRAY[]::float8[]) WITHIN GROUP (ORDER BY v)
              FROM (VALUES ('1 day'::interval), ('3 days'::interval)) s(v)
        """) == [['{"1 day 12:00:00","1 day 06:00:00","1 day","3 days"}', "{NULL,NULL}", "{}"]]
        assert peer.query("""
            SELECT percentile_disc(ARRAY[1.5]::float8[]) WITHIN GROUP (ORDER BY v),
                   percentile_cont(ARRAY[1.5]::float8[]) WITHIN GROUP (ORDER BY v)
              FROM (VALUES (NULL::int)) s(v)
        """) == [[None, None]]
        assert cycle(peer, [parse("""
            SELECT percentile_cont(ARRAY[0.25,1.5]::float8[]) WITHIN GROUP (ORDER BY v)
              FROM (VALUES (1),(2)) s(v)
        """), bind(), execute], with_message=True) == [
            (b"E", "22003", "percentile value 1.5 is not between 0 and 1")
        ]
        for expression, name in (
            ("mode(1)", "mode"),
            ("mode(1) OVER ()", "mode"),
            ("percentile_disc(0.5::float8, 1)", "percentile_disc"),
            ("percentile_cont(0.5::float8, 1::float8)", "percentile_cont"),
            ("pg_catalog.percentile_disc(0.5::float8, 1) OVER ()", "pg_catalog.percentile_disc"),
        ):
            assert cycle(peer, [parse(f"SELECT {expression}")], with_message=True) == [
                (b"E", "42809", f"WITHIN GROUP is required for ordered-set aggregate {name}")
            ], expression
        assert cycle(peer, [parse("SELECT percentile_disc(1)")], with_message=True) == [
            (b"E", "42883", "function percentile_disc(integer) does not exist")
        ]
        peer.query("CREATE FUNCTION public.percentile_disc(float8,integer) RETURNS integer LANGUAGE sql AS 'SELECT $2'")
        try:
            assert peer.query("SELECT percentile_disc(0.5::float8, 42)") == [["42"]]
            assert cycle(peer, [parse("SELECT percentile_disc(0.5::float8,42) OVER ()")], with_message=True) == [
                (b"E", "42809", "OVER specified, but percentile_disc is not a window function nor an aggregate function")
            ]
        finally:
            peer.query("DROP FUNCTION public.percentile_disc(float8,integer)")
        hypothetical = ", ".join(
            f"{name}(1,2) WITHIN GROUP (ORDER BY a,b DESC NULLS LAST)"
            for name in ("rank", "dense_rank", "percent_rank", "cume_dist")
        )
        query = f"""
            SELECT {hypothetical}
              FROM (VALUES (1,2),(0,3),(0,3),(0,NULL),(1,3),(1,2),(NULL,4)) s(a,b)
        """
        assert peer.query(query) == [["5", "4", "0.5714285714285714", "0.875"]]
        assert peer.query(query + "WHERE false") == [["1", "1", "0", "1"]]
        assert peer.query("""
            SELECT dense_rank(true) WITHIN GROUP (ORDER BY v),
                   mode() WITHIN GROUP (ORDER BY v), count(DISTINCT v ORDER BY v)
              FROM (VALUES (false),(false),(true),(NULL)) s(v)
        """) == [["2", "f", "2"]]
        peer.query(f"CREATE VIEW within_group_hypothetical_view AS {query}")
        try:
            [[definition]] = peer.query("SELECT pg_get_viewdef('within_group_hypothetical_view'::regclass)")
            assert peer.query(definition) == [["5", "4", "0.5714285714285714", "0.875"]], definition
        finally:
            peer.query("DROP VIEW within_group_hypothetical_view")
        assert peer.query("""
            SELECT rank(g, 2::smallint) WITHIN GROUP (ORDER BY a,b DESC) FILTER (WHERE a > 0)
              FROM (VALUES (1::bigint, 1, 3), (1,1,2), (1,0,9), (2,1,3), (2,2,1)) s(g,a,b)
             GROUP BY g ORDER BY g
        """) == [["2"], ["2"]]
        for expression, message in (
            ("sum(1 ORDER BY 2) WITHIN GROUP (ORDER BY 3)",
             "cannot use multiple ORDER BY clauses with WITHIN GROUP"),
            ("sum(DISTINCT 1) WITHIN GROUP (ORDER BY 2)",
             "cannot use DISTINCT with WITHIN GROUP"),
            ("count(VARIADIC ARRAY[1,2]) WITHIN GROUP (ORDER BY 2)",
             "cannot use VARIADIC with WITHIN GROUP"),
        ):
            sql = f"SELECT {expression}"
            assert cycle(peer, [parse(sql)], with_message=True, error_fields=("P",)) == [
                (b"E", "42601", message, str(sql.index("WITHIN GROUP") + 1))
            ], expression
        assert cycle(peer, [parse("SELECT * FROM f(1) WITHIN GROUP (ORDER BY 2)")]) == [
            (b"E", "42601")
        ]
        for suffix in ("FILTER (WHERE )", "OVER (ORDER BY )"):
            sql = f"SELECT sum(DISTINCT 1) WITHIN GROUP (ORDER BY 2) {suffix}"
            assert cycle(peer, [parse(sql)], with_message=True) == [
                (b"E", "42601", 'syntax error at or near ")"')
            ], sql
        for expression, message, hint in (
            ("mode(1) WITHIN GROUP (ORDER BY 2)", "function mode(integer, integer) does not exist", None),
            ("percentile_cont() WITHIN GROUP (ORDER BY 0.5::float8, 2::float8)",
             "function percentile_cont(double precision, double precision) does not exist",
             "There is an ordered-set aggregate percentile_cont, but it requires 1 direct argument, not 0."),
            ("rank(1,2) WITHIN GROUP (ORDER BY 3)", "function rank(integer, integer, integer) does not exist",
             "To use the hypothetical-set aggregate rank, the number of hypothetical direct arguments "
             "(here 2) must match the number of ordering columns (here 1)."),
            ("dense_rank(1) WITHIN GROUP (ORDER BY 'x'::text)",
             "WITHIN GROUP types text and integer cannot be matched", None),
        ):
            expected = "42804" if message.startswith("WITHIN GROUP types") else "42883"
            sql = f"SELECT {expression}"
            result = cycle(peer, [parse(sql)], with_message=True, error_fields=("H",))
            if hint is None:
                [(tag, state, actual, _)] = result
                assert (tag, state, actual) == (b"E", expected, message), sql
            else:
                assert result == [(b"E", expected, message, hint)], sql
        peer.query("CREATE FUNCTION within_group_scalar(integer) RETURNS integer LANGUAGE sql AS 'SELECT $1'")
        peer.query("CREATE PROCEDURE within_group_procedure(integer) LANGUAGE sql AS 'SELECT $1'")
        try:
            for name, message in (
                ("within_group_scalar", "WITHIN GROUP specified, but within_group_scalar is not an aggregate function"),
                ("within_group_procedure", "within_group_procedure(integer) is a procedure"),
            ):
                sql = f"SELECT {name}() WITHIN GROUP (ORDER BY 1)"
                assert cycle(peer, [parse(sql)], with_message=True) == [(b"E", "42809", message)], sql
        finally:
            peer.query("DROP PROCEDURE within_group_procedure(integer)")
            peer.query("DROP FUNCTION within_group_scalar(integer)")
        for sql in (
            "SELECT sum(true) FILTER (WHERE missing_filter)",
            "SELECT sum(true) FILTER (WHERE missing_filter) OVER ()",
            "SELECT string_agg(1,2) FILTER (WHERE missing_filter)",
            "SELECT string_agg(1,2) FILTER (WHERE missing_filter) OVER ()",
            "SELECT lead(value => 1, value => 2) FILTER (WHERE missing_filter) OVER ()",
            "SELECT rank($1) FILTER (WHERE missing_filter) OVER ()",
            "SELECT sum(1 ORDER BY missing_sort_key) FILTER (WHERE missing_filter)",
            "SELECT sum(row_number() OVER ()) FILTER (WHERE missing_filter)",
            "SELECT sum(row_number() OVER ()) FILTER (WHERE missing_filter) OVER ()",
            "SELECT sum(1 ORDER BY row_number() OVER ()) FILTER (WHERE missing_filter)",
            "SELECT sum(1) WITHIN GROUP (ORDER BY 2) FILTER (WHERE missing_filter)",
        ):
            assert cycle(peer, [parse(sql)], with_message=True) == [
                (b"E", "42703", 'column "missing_filter" does not exist')
            ], sql
        assert cycle(peer, [parse("SELECT sum(missing_operand) FILTER (WHERE missing_filter)")],
                     with_message=True) == [(b"E", "42703", 'column "missing_operand" does not exist')]
        for expression, state, message in (
            ("sum(1) WITHIN GROUP (ORDER BY 2)",
             "42883", "function sum(integer, integer) does not exist"),
            ("count(*) WITHIN GROUP (ORDER BY 2)",
             "42809", "count is not an ordered-set aggregate, so it cannot have WITHIN GROUP"),
            ("lower() WITHIN GROUP (ORDER BY 'A'::text)",
             "42809", "WITHIN GROUP specified, but lower is not an aggregate function"),
            ("ntile() WITHIN GROUP (ORDER BY 2) OVER ()",
             "42809", "window function ntile cannot have WITHIN GROUP"),
            ("percentile_cont(0.5) WITHIN GROUP (ORDER BY 2) OVER ()",
             "0A000", "OVER is not supported for ordered-set aggregate percentile_cont"),
            ("sum(1) WITHIN GROUP (ORDER BY missing_operand) FILTER (WHERE missing_filter)",
             "42703", 'column "missing_operand" does not exist'),
            ("sum(1) WITHIN GROUP (ORDER BY missing_operand) OVER ()",
             "42703", 'column "missing_operand" does not exist'),
            ("sum(missing_operand, 1) OVER ()",
             "42703", 'column "missing_operand" does not exist'),
            ("sum(missing_operand, 1) FILTER (WHERE missing_filter) OVER ()",
             "42703", 'column "missing_operand" does not exist'),
            ("pg_catalog.sum(1, 2) OVER ()",
             "42883", "function pg_catalog.sum(integer, integer) does not exist"),
        ):
            assert cycle(peer, [parse(f"SELECT {expression}")], with_message=True) == [
                (b"E", state, message)
            ], expression
        for expression, state, message in (
            ("sum(row_number() OVER (ORDER BY missing_window_key)) FILTER (WHERE 1)",
             "42804", "argument of FILTER must be type boolean, not type integer"),
            ("sum(row_number() OVER missing_window) FILTER (WHERE 1)",
             "42704", 'window "missing_window" does not exist'),
            ("sum((row_number() OVER ())::text) FILTER (WHERE true)",
             "42883", "function sum(text) does not exist"),
            ("sum(row_number() OVER ()) FILTER (WHERE true)",
             "42803", "aggregate function calls cannot contain window function calls"),
            ("sum(1 ORDER BY row_number() OVER ())",
             "42803", "aggregate function calls cannot contain window function calls"),
            ("sum(row_number() OVER ()) FILTER (WHERE true) OVER ()",
             "42P20", "window function calls cannot be nested"),
            ("lead(row_number() OVER ()) OVER ()",
             "42P20", "window function calls cannot be nested"),
        ):
            assert cycle(peer, [parse(f"SELECT {expression}")], with_message=True) == [
                (b"E", state, message)
            ], expression
        for function, state in (("count", "42P08"), ("array_agg", "42725")):
            assert cycle(peer, [parse(f"SELECT {function}($1) FILTER (WHERE $1)")]) == [
                (b"E", state)
            ]
            assert cycle(peer, [
                parse(f"""SELECT {function}($1 COLLATE "C") FILTER (WHERE $1::text='x')""")
            ]) == [(b"E", state)]
        for function in ("lower", "pg_catalog.lower", "abs", "octet_length", "format"):
            sql = f"SELECT {function}($1) FILTER (WHERE $1)"
            assert cycle(peer, [parse(sql)], with_message=True) == [
                (b"E", "42809", f"FILTER specified, but {function} is not an aggregate function")
            ], sql
            assert cycle(peer, [parse(sql, (16,))]) == [(b"E", "42883")], sql
        for function in ("pg_catalog.lower", "pg_catalog.format"):
            sql = f"SELECT {function}($1) FILTER (WHERE $1)"
            assert cycle(peer, [parse(sql, (16,))], with_message=True) == [
                (b"E", "42883", f"function {function}(boolean) does not exist")
            ], sql
        for function in ("format", "pg_catalog.format"):
            call = f"SELECT {function}('%s', VARIADIC $1)"
            for types in ((), (16,)):
                assert cycle(peer, [parse(call + " FILTER (WHERE $1)", types)], with_message=True) == [
                    (b"E", "42809", f"FILTER specified, but {function} is not an aggregate function")
                ], call
            assert cycle(peer, [parse(call, (16,))]) == [(b"E", "42804")], call
        for function in ("int4", "uuid"):
            call = f"SELECT {function}('nonsense')"
            assert cycle(peer, [parse(call + " FILTER (WHERE true)")], with_message=True) == [
                (b"E", "42809", f"FILTER specified, but {function} is not an aggregate function")
            ], call
            assert cycle(peer, [parse(call)]) == [(b"E", "22P02")], call
        assert cycle(peer, [parse("SELECT pg_catalog.int4($1) FILTER (WHERE $1::text='x')")],
                     with_message=True) == [
            (b"E", "42725", "function pg_catalog.int4(unknown) is not unique")
        ]
        assert cycle(peer, [parse("SELECT random(min => $1, max => 1) FILTER (WHERE $1)")],
                     with_message=True) == [
            (b"E", "42809", "FILTER specified, but random is not an aggregate function")
        ]
        assert cycle(peer, [parse("SELECT current_setting(setting_name => $1) FILTER (WHERE $1)")],
                     with_message=True) == [
            (b"E", "42883", "function current_setting(setting_name => unknown) does not exist")
        ]
        for call in ('sum($1 COLLATE "p12_nonexistent_collation") FILTER (WHERE missing_filter) OVER ()',
                     'string_agg($1 COLLATE "p12_nonexistent_collation", \'x\') FILTER (WHERE missing_filter)'):
            assert cycle(peer, [parse(f"SELECT {call}")]) == [(b"E", "42704")], call
        assert cycle(peer, [
            parse("SELECT count($1) FILTER (WHERE $1), array_agg($1) FILTER (WHERE $1)", (16,)),
            bind((b"true",)), execute,
        ]) == [(b"D", struct.pack("!Hi", 2, 1) + b"1" + struct.pack("!i", 3) + b"{t}")]
        peer.query("CREATE FUNCTION public.sum(value boolean) RETURNS boolean RETURN value")
        peer.query("CREATE FUNCTION public.sum(value boolean, ignored integer) RETURNS boolean RETURN value")
        try:
            for argument in ("true", "'00000000-0000-0000-0000-000000000001'::uuid"):
                assert cycle(peer, [parse(f"SELECT sum({argument}) FILTER (WHERE missing_filter)")],
                             with_message=True) == [(b"E", "42703", 'column "missing_filter" does not exist')]
            assert cycle(peer, [parse("SELECT sum(true) FILTER (WHERE true)"), bind(), execute],
                         with_message=True) == [(b"E", "42809", "FILTER specified, but sum is not an aggregate function")]
            for call in ("sum(true, 'oops') FILTER (WHERE true)",
                         "sum(true, $1) FILTER (WHERE $1::boolean)",
                         "sum(value => 'notbool') FILTER (WHERE true)",
                         "sum(true, 'oops') FILTER (WHERE true) OVER ()"):
                assert cycle(peer, [parse(f"SELECT {call}")], with_message=True) == [
                    (b"E", "42809", "FILTER specified, but sum is not an aggregate function")
                ], call
            assert peer.query("SELECT sum(i) FILTER (WHERE i>1) FROM (VALUES (1),(2)) v(i)") == [["2"]]
            assert peer.query("SELECT i, sum(i) FILTER (WHERE i>1) OVER () "
                              "FROM (VALUES (1),(2)) v(i) ORDER BY i") == [["1", "2"], ["2", "2"]]
            for argument in ("$1", "value => $1"):
                assert cycle(peer, [parse(f"SELECT public.sum({argument}) FILTER (WHERE $1::integer=1)")],
                             with_message=True) == [
                    (b"E", "42809", "FILTER specified, but public.sum is not an aggregate function")
                ]
            assert cycle(peer, [parse("SELECT public.sum(1)")], with_message=True) == [
                (b"E", "42883", "function public.sum(integer) does not exist")
            ]
            assert cycle(peer, [parse("SELECT public.sum(DISTINCT true) FILTER (WHERE true)")],
                         with_message=True) == [
                (b"E", "42809", "DISTINCT specified, but public.sum is not an aggregate function")
            ]
            for call, decoration in (("sum(DISTINCT true)", "DISTINCT"),
                                     ("sum(true ORDER BY true)", "ORDER BY")):
                assert cycle(peer, [parse(f"SELECT {call}")], with_message=True) == [
                    (b"E", "42809", f"{decoration} specified, but sum is not an aggregate function")
                ]
        finally:
            peer.query("DROP FUNCTION public.sum(boolean,integer)")
            peer.query("DROP FUNCTION public.sum(boolean)")
        peer.query("CREATE PROCEDURE public.sum(value boolean, ignored text) LANGUAGE SQL AS 'SELECT 1'")
        try:
            for arguments, signature in (("true, 'x'::text", "boolean, text"),
                                         ("value => true, ignored => 'x'::text",
                                          "value => boolean, ignored => text")):
                result = cycle(peer, [parse(f"SELECT sum({arguments}) FILTER (WHERE true)")],
                               with_message=True)
                assert result == [(b"E", "42809", f"sum({signature}) is a procedure")], result
        finally:
            peer.query("DROP PROCEDURE public.sum(boolean,text)")


def verify_native_routine_replacement(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for declaration, code, message in (
            ('FUNCTION pg_catalog.format(text, VARIADIC "any") RETURNS text LANGUAGE sql AS \'SELECT NULL\'',
             "42P13", 'SQL functions cannot have arguments of type "any"'),
            ('FUNCTION pg_catalog.format(text, VARIADIC "any") RETURNS text LANGUAGE plpgsql AS \'BEGIN RETURN NULL; END\'',
             "0A000", 'PL/pgSQL functions cannot accept type "any"'),
            ("FUNCTION public.p12_bad_variadic(VARIADIC integer) RETURNS integer LANGUAGE sql AS 'SELECT 1'",
             "42P13", "VARIADIC parameter must be an array"),
            ("FUNCTION public.p12_bad_variadic(VARIADIC integer[], integer) RETURNS integer LANGUAGE sql AS 'SELECT 1'",
             "42P13", "VARIADIC parameter must be the last input parameter"),
            ("PROCEDURE public.p12_bad_variadic(VARIADIC integer[], OUT n integer) LANGUAGE sql AS 'SELECT 1'",
             "42P13", "VARIADIC parameter must be the last parameter"),
            ("FUNCTION pg_catalog.pg_get_publication_tables(VARIADIC text[]) "
             "RETURNS SETOF record LANGUAGE sql AS 'SELECT 1'",
             "42P13", "cannot change return type of existing function"),
        ):
            assert cycle(peer, [parse("CREATE OR REPLACE " + declaration), bind(), execute], with_message=True) == [
                (b"E", code, message)
            ], declaration

        def bind_scalar(statement, expected):
            value = str(expected).encode()
            assert cycle(peer, [bind(statement=statement), execute]) == [
                (b"D", struct.pack("!Hi", 1, len(value)) + value)
            ], (statement, expected)

        peer.query("BEGIN")
        try:
            peer.query("CREATE FUNCTION public.p12_typed_variadic(prefix integer, VARIADIC vals integer[]) "
                       "RETURNS integer LANGUAGE sql AS 'SELECT prefix + coalesce(cardinality(vals),100)'")
            peer.query("CREATE FUNCTION public.p12_typed_variadic(integer, integer) "
                       "RETURNS integer LANGUAGE sql AS 'SELECT 77'")
            assert peer.query("SELECT public.p12_typed_variadic(10,20), public.p12_typed_variadic(10,20,30), "
                              "public.p12_typed_variadic(10, VARIADIC ARRAY[]::integer[]), "
                              "public.p12_typed_variadic(10, VARIADIC NULL::integer[])") == [
                ["77", "12", "10", "110"]
            ]
            assert peer.query("SELECT provariadic::text, proargmodes::text, pg_get_function_arguments(oid) "
                              "FROM pg_proc WHERE oid='public.p12_typed_variadic(integer,integer[])'::regprocedure") == [
                ["23", "{i,v}", "prefix integer, VARIADIC vals integer[]"]
            ]
            peer.query("CREATE FUNCTION public.p12_variadic_lower(VARIADIC vals integer[]) RETURNS integer "
                       "LANGUAGE plpgsql AS 'BEGIN RETURN array_lower(vals,1); END'")
            assert peer.query("SELECT public.p12_variadic_lower(VARIADIC '[0:1]={10,20}'::integer[])") == [["0"]]
            peer.query("CREATE FUNCTION public.p12_variadic_table(VARIADIC vals integer[]) RETURNS TABLE(n integer) "
                       "LANGUAGE sql AS 'SELECT cardinality(vals)'")
            assert peer.query("SELECT * FROM public.p12_variadic_table(10,20)") == [["2"]]
            assert peer.query("SELECT proargmodes::text, pg_get_function_result(oid) "
                              "FROM pg_proc WHERE oid='public.p12_variadic_table(integer[])'::regprocedure") == [
                ["{v,t}", "TABLE(n integer)"]
            ]
            peer.query("CREATE FUNCTION public.p12_view_args(VARIADIC vals integer[]) "
                       "RETURNS integer LANGUAGE sql AS 'SELECT cardinality(vals)'")
            peer.query("CREATE VIEW p12_packed_args AS SELECT public.p12_view_args(10,20) AS n")
            peer.query("CREATE OR REPLACE FUNCTION public.p12_view_args(vals integer[]) "
                       "RETURNS integer LANGUAGE sql AS 'SELECT cardinality(vals) + 10'")
            assert peer.query("SELECT n FROM p12_packed_args") == [["12"]]
            peer.query("CREATE VIEW p12_plain_array AS SELECT public.p12_view_args(ARRAY[10,20]) AS n")
            peer.query("CREATE OR REPLACE FUNCTION public.p12_view_args(VARIADIC vals integer[]) "
                       "RETURNS integer LANGUAGE sql AS 'SELECT cardinality(vals) + 20'")
            assert peer.query("SELECT n FROM p12_plain_array") == [["22"]]
            peer.query("CREATE VIEW p12_native_packed_args AS SELECT count(*) AS n "
                       "FROM pg_catalog.pg_get_publication_tables('p12_missing_pub'::text)")
            peer.query("CREATE VIEW p12_replaced_abs AS "
                       "SELECT pg_catalog.abs(n) AS n FROM (VALUES (-7), (NULL::integer)) AS t(n)")
            for name in (b"p12_abs_old", b"p12_abs_delayed"):
                assert cycle(peer, [parse("SELECT pg_catalog.abs(-7::integer)", name=name)]) == []
            for name in (b"p12_abs_view_old", b"p12_abs_view_delayed"):
                assert cycle(peer, [parse("SELECT n FROM p12_replaced_abs ORDER BY n LIMIT 1", name=name)]) == []
            bind_scalar(b"p12_abs_old", 7)
            bind_scalar(b"p12_abs_view_old", 7)
            peer.query("CREATE OR REPLACE FUNCTION pg_catalog.abs(integer) "
                       "RETURNS integer LANGUAGE sql AS 'SELECT 19'")
            bind_scalar(b"p12_abs_old", 7)
            bind_scalar(b"p12_abs_delayed", 19)
            bind_scalar(b"p12_abs_view_old", 7)
            bind_scalar(b"p12_abs_view_delayed", 19)
            assert cycle(peer, [parse("SELECT pg_catalog.abs(-7::integer)", name=b"p12_abs_inline")]) == []
            bind_scalar(b"p12_abs_inline", 19)
            assert peer.query("SELECT pg_catalog.abs(-7::integer), "
                              "to_regprocedure('pg_catalog.abs(integer)')::oid") == [["19", "1397"]]
            assert peer.query("SELECT prosrc FROM pg_proc WHERE oid=1397") == [["SELECT 19"]]
            assert peer.query("SELECT n FROM p12_replaced_abs") == [["19"], ["19"]]
            peer.query("CREATE VIEW p12_replaced_abs_late AS SELECT pg_catalog.abs(-7::integer) AS n")
            assert cycle(peer, [parse("SELECT n FROM p12_replaced_abs_late", name=b"p12_abs_view_late")]) == []
            bind_scalar(b"p12_abs_view_late", 19)
            peer.query("ALTER FUNCTION pg_catalog.abs(integer) SET SCHEMA public")
            assert peer.query("SELECT public.abs(-7::integer), "
                              "to_regprocedure('public.abs(integer)')::oid") == [["19", "1397"]]
            assert peer.query("SELECT refobjid FROM pg_depend WHERE classid=1255 AND objid=1397 "
                              "AND refclassid=2615") == [["2200"]]
            assert peer.query("SELECT n FROM p12_replaced_abs") == [["19"], ["19"]]
            peer.query("CREATE OR REPLACE FUNCTION public.abs(integer) "
                       "RETURNS integer LANGUAGE sql AS 'SELECT 1; SELECT 41'")
            bind_scalar(b"p12_abs_delayed", 19)
            bind_scalar(b"p12_abs_inline", 19)
            bind_scalar(b"p12_abs_view_old", 7)
            bind_scalar(b"p12_abs_view_delayed", 19)
            bind_scalar(b"p12_abs_view_late", 19)
            assert peer.query("SELECT n FROM p12_replaced_abs_late") == [["7"]]
            assert peer.query("SELECT public.abs(-7::integer), public.abs(NULL::integer)") == [["7", None]]
            peer.query("ALTER FUNCTION public.abs(integer) SET SCHEMA pg_catalog")
            peer.query("SAVEPOINT before_drop_replacement")
            assert cycle(peer, [parse("DROP FUNCTION pg_catalog.abs(integer)"), bind(), execute]) == [
                (b"E", "2BP01")
            ]
            peer.query("ROLLBACK TO before_drop_replacement")
            peer.query("CREATE OR REPLACE FUNCTION pg_catalog.bit_length(text) "
                       "RETURNS integer LANGUAGE sql AS 'SELECT 1; SELECT 41'")
            assert peer.query("SELECT pg_catalog.bit_length('x'), "
                              "to_regprocedure('pg_catalog.bit_length(text)')::oid") == [["41", "1811"]]
            assert cycle(peer, [parse("SELECT pg_catalog.bit_length('x')", name=b"p12_bit_live")]) == []
            bind_scalar(b"p12_bit_live", 41)
            peer.query("CREATE OR REPLACE FUNCTION pg_catalog.bit_length(text) "
                       "RETURNS integer LANGUAGE plpgsql AS 'BEGIN RETURN 43; END'")
            bind_scalar(b"p12_bit_live", 43)
            peer.query("CREATE FUNCTION public.p12_named_out(integer, OUT n integer, OUT label text) "
                       "LANGUAGE sql AS 'SELECT $1+1, ''value''::text'")
            assert peer.query("SELECT (public.p12_named_out(5)).*") == [["6", "value"]]
            assert peer.query("SELECT pg_get_function_arguments('public.p12_named_out(integer)'::regprocedure), "
                              "pg_get_function_result('public.p12_named_out(integer)'::regprocedure)") == [
                ["integer, OUT n integer, OUT label text", "record"]
            ]
            peer.query("CREATE FUNCTION public.p12_pl_out(integer, OUT n integer) "
                       "LANGUAGE plpgsql AS 'BEGIN n := $1 + 1; END'")
            assert peer.query("SELECT public.p12_pl_out(5), public.p12_pl_out(NULL)") == [["6", None]]
            peer.query("CREATE FUNCTION public.p12_pl_inout(INOUT n integer, OUT label text) "
                       "LANGUAGE plpgsql AS 'BEGIN n := n + 2; label := ''value''; RETURN; END'")
            assert peer.query("SELECT * FROM public.p12_pl_inout(5)") == [["7", "value"]]
            peer.query("CREATE FUNCTION public.p12_pl_out_set(OUT n integer, OUT label text) "
                       "RETURNS SETOF record LANGUAGE plpgsql AS "
                       "'BEGIN n := 1; RETURN NEXT; n := 2; label := ''two''; RETURN NEXT; END'")
            assert peer.query("SELECT * FROM public.p12_pl_out_set()") == [["1", None], ["2", "two"]]
            peer.query("SAVEPOINT before_invalid_out_return")
            bad_return = "CREATE FUNCTION public.p12_pl_bad(OUT n integer) LANGUAGE plpgsql AS 'BEGIN RETURN 1; END'"
            assert cycle(peer, [parse(bad_return), bind(), execute], with_message=True) == [
                (b"E", "42804", "RETURN cannot have a parameter in function with OUT parameters")
            ]
            peer.query("ROLLBACK TO before_invalid_out_return")
            peer.query("SAVEPOINT before_record_shape_change")
            bad = "CREATE OR REPLACE FUNCTION pg_catalog.pg_control_checkpoint() RETURNS record LANGUAGE sql AS 'SELECT 1'"
            assert cycle(peer, [parse(bad), bind(), execute], with_message=True) == [
                (b"E", "42P13", "cannot change return type of existing function")
            ]
            peer.query("ROLLBACK TO before_record_shape_change")
            probe = "SELECT (pg_catalog.pg_control_checkpoint()).timeline_id"
            builtin = peer.query(probe)
            [[declaration]] = peer.query("SELECT pg_get_function_arguments(3442)")
            assert len(declaration.split(", ")) == 20
            body = "SELECT " + ", ".join("NULL::" + field.split(" ", 2)[2] for field in declaration.split(", "))
            peer.query(f"CREATE OR REPLACE FUNCTION pg_catalog.pg_control_checkpoint({declaration}) "
                       f"LANGUAGE sql AS '{body}'")
            assert peer.query("SELECT prosrc FROM pg_proc WHERE oid=3442") == [[body]]
            assert peer.query(probe) == builtin
            for kind, oid in (("integer", 1067), ("bigint", 1069)):
                peer.query(f"CREATE OR REPLACE FUNCTION pg_catalog.generate_series({kind}, {kind}) "
                           f"RETURNS SETOF {kind} LANGUAGE sql AS 'SELECT 91::{kind}'")
                call = f"pg_catalog.generate_series(2::{kind}, 4::{kind})"
                assert peer.query(f"SELECT {call}") == [["2"], ["3"], ["4"]]
                assert peer.query(f"SELECT * FROM {call} WITH ORDINALITY") == [["2", "1"], ["3", "2"], ["4", "3"]]
                assert peer.query(f"SELECT * FROM pg_catalog.generate_series(NULL::{kind}, 4::{kind})") == []
                assert peer.query(f"SELECT prosrc FROM pg_proc WHERE oid={oid}") == [[f"SELECT 91::{kind}"]]
            acl = "pg_catalog.aclexplode(ARRAY['postgres=r/postgres'::aclitem])"
            acl_rows = peer.query(f"SELECT * FROM {acl}")
            [[declaration]] = peer.query("SELECT pg_get_function_arguments(1689)")
            peer.query(f"CREATE OR REPLACE FUNCTION pg_catalog.aclexplode({declaration}) RETURNS SETOF record "
                       "LANGUAGE sql AS 'SELECT 0::oid, 0::oid, ''none''::text, false'")
            assert peer.query(f"SELECT * FROM {acl}") == acl_rows
            assert peer.query(f"SELECT ({acl}).*") == acl_rows
            [[declaration]] = peer.query("SELECT pg_get_function_arguments(6119)")
            body = "SELECT indexrelid, indrelid, indkey, indpred FROM pg_catalog.pg_index LIMIT 0"
            prefix = "SELECT count(*) FROM pg_catalog.pg_get_publication_tables"
            for mode in ("variadic", "ordinary"):
                arguments = declaration if mode == "variadic" else declaration.removeprefix("VARIADIC ")
                peer.query(f"CREATE OR REPLACE FUNCTION pg_catalog.pg_get_publication_tables({arguments}) "
                           f"RETURNS SETOF record LANGUAGE sql AS '{body}'")
                assert peer.query("SELECT provariadic::text, prosrc FROM pg_proc WHERE oid=6119") == [
                    ["25" if mode == "variadic" else "0", body]
                ]
                empty = "(VARIADIC ARRAY[]::text[])" if mode == "variadic" else "(ARRAY[]::text[])"
                assert peer.query(prefix + empty) == [["0"]]
                assert peer.query(prefix + "(ARRAY[]::text[],1259::oid)") == [["0"]]
                peer.query("SAVEPOINT before_missing_publication")
                call = "('p12_missing_pub'::text)" if mode == "variadic" else "(ARRAY['p12_missing_pub'])"
                assert cycle(peer, [parse(prefix + call), bind(), execute], with_message=True) == [
                    (b"E", "42704", 'publication "p12_missing_pub" does not exist')
                ]
                peer.query("ROLLBACK TO before_missing_publication")
            peer.query("SAVEPOINT before_removed_variadic_call")
            assert cycle(peer, [parse(prefix + "('p12_var_pub'::text,'p12_var_pub'::text)")]) == [(b"E", "42883")]
            peer.query("ROLLBACK TO before_removed_variadic_call")
            assert cycle(peer, [parse("SELECT n FROM p12_native_packed_args"), bind(), execute], with_message=True) == [
                (b"E", "42704", 'publication "p12_missing_pub" does not exist')
            ]
            peer.query("ROLLBACK TO before_removed_variadic_call")
        finally:
            peer.query("ROLLBACK")
        assert peer.query("SELECT pg_catalog.abs(-7::integer), pg_catalog.bit_length('x')") == [["7", "8"]]


def verify_bootstrap_scalar_rename(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("BEGIN")
        try:
            peer.query("CREATE TABLE p12_native_rename_input (v integer)")
            peer.query("INSERT INTO p12_native_rename_input VALUES (-6)")
            peer.query("CREATE VIEW p12_before_native_rename AS SELECT abs(v) FROM p12_native_rename_input")
            peer.query("ALTER FUNCTION pg_catalog.abs(integer) RENAME TO retained_abs")
            assert peer.query("SELECT oid::text, proname, prosrc FROM pg_proc WHERE oid=1397") == [
                ["1397", "retained_abs", "int4abs"]
            ]
            assert peer.query("SELECT pg_catalog.retained_abs(-7::int4), pg_catalog.abs(-8::float8), "
                              "1397::regprocedure::text") == [["7", "8", "retained_abs(integer)"]]
            assert peer.query("SELECT * FROM p12_before_native_rename") == [["6"]]
            definition = peer.query("SELECT pg_get_viewdef('p12_before_native_rename'::regclass)")[0][0]
            assert "retained_abs(" in definition.replace('"', ""), definition
            peer.query("CREATE FUNCTION public.retained_abs(integer) RETURNS integer "
                       "LANGUAGE sql AS 'SELECT 999'")
            peer.query("SET LOCAL search_path TO public, pg_catalog")
            assert peer.query("SELECT retained_abs(-7), * FROM p12_before_native_rename") == [["999", "6"]]
            definition = peer.query("SELECT pg_get_viewdef('p12_before_native_rename'::regclass)")[0][0]
            assert "pg_catalog.retained_abs(" in definition.replace('"', ""), definition
            peer.query('SET LOCAL search_path TO "$user", public')
            peer.query("CREATE VIEW p12_after_native_rename AS SELECT retained_abs(v) FROM p12_native_rename_input")
            peer.query("ALTER FUNCTION pg_catalog.retained_abs(integer) RENAME TO abs")
            assert peer.query("SELECT * FROM p12_after_native_rename") == [["6"]]
            peer.query("SAVEPOINT duplicate_native_rename")
            assert cycle(peer, [parse("ALTER FUNCTION pg_catalog.abs(integer) RENAME TO abs"),
                                bind(), execute], with_message=True) == [
                (b"E", "42723", 'function abs(integer) already exists in schema "pg_catalog"')
            ]
            peer.query("ROLLBACK TO SAVEPOINT duplicate_native_rename")
            peer.query("RELEASE SAVEPOINT duplicate_native_rename")
            peer.query("ALTER FUNCTION pg_catalog.generate_series(integer,integer) RENAME TO retained_series")
            assert peer.query("SELECT * FROM pg_catalog.retained_series(1,2)") == [["1"], ["2"]]
            peer.query("ALTER FUNCTION pg_catalog.abs(integer) RENAME TO concat")
            assert peer.query("SELECT pg_catalog.concat(-7::int4), pg_catalog.concat(1, 'x')") == [["7", "1x"]]
            peer.query("ALTER FUNCTION pg_catalog.concat(integer) RENAME TO row_number")
            assert peer.query("SELECT pg_catalog.row_number(-7::int4)") == [["7"]]
            peer.query('ALTER FUNCTION pg_catalog.row_number(integer) RENAME TO "user"')
            assert peer.query('SELECT pg_catalog."user"(-7::int4)') == [["7"]]
            peer.query("ALTER FUNCTION pg_catalog.jsonb_set(jsonb,text[],jsonb,boolean) RENAME TO random")
            assert peer.query("SELECT pg_catalog.random(jsonb_in => '{}'::jsonb, path => '{x}'::text[], "
                              "replacement => '1'::jsonb, create_if_missing => true)->>'x'") == [["1"]]
            peer.query("CREATE TABLE p12_native_array_input (v integer[])")
            peer.query("INSERT INTO p12_native_array_input VALUES (ARRAY[1,2])")
            peer.query("CREATE VIEW p12_array_length_view AS SELECT array_length(v,1) "
                       "FROM p12_native_array_input")
            peer.query("ALTER FUNCTION pg_catalog.array_length(anyarray,integer) RENAME TO retained_array_length")
            peer.query("CREATE FUNCTION public.retained_array_length(integer[],integer) RETURNS integer "
                       "LANGUAGE sql AS 'SELECT 99'")
            assert peer.query("SELECT retained_array_length(ARRAY[1,2],1), * FROM p12_array_length_view") == [
                ["99", "2"]
            ]
            definition = peer.query("SELECT pg_get_viewdef('p12_array_length_view'::regclass)")[0][0]
            assert "pg_catalog.retained_array_length(" in definition.replace('"', ""), definition
            peer.query('ALTER FUNCTION pg_catalog.concat("any") RENAME TO retained_concat')
            assert peer.query("SELECT pg_catalog.retained_concat(1, 'x')") == [["1x"]]
            peer.query("ALTER FUNCTION pg_catalog.random(integer,integer) RENAME TO retained_random")
            assert peer.query("SELECT pg_catalog.retained_random(max => 9, min => 9)") == [["9"]]
        finally:
            peer.query("ROLLBACK")


def verify_native_aggregate_window_rename(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("BEGIN")
        try:
            peer.query("ALTER AGGREGATE pg_catalog.sum(integer) RENAME TO shared_native_call")
            peer.query("ALTER AGGREGATE pg_catalog.avg(bigint) RENAME TO shared_native_call")
            peer.query("ALTER FUNCTION pg_catalog.abs(double precision) RENAME TO shared_native_call")
            assert peer.query("SELECT shared_native_call(v) FILTER (WHERE v > 1) "
                              "FROM (VALUES (1),(2)) s(v)") == [["2"]]
            assert peer.query("SELECT shared_native_call(v)::int8 FROM (VALUES (2::int8),(4::int8)) s(v)") == [["3"]]
            assert peer.query("SELECT shared_native_call(-7::float8)") == [["7"]]
            assert peer.query("SELECT shared_native_call(v) OVER (ORDER BY v) "
                              "FROM (VALUES (1),(2)) s(v) ORDER BY v") == [["1"], ["3"]]
            peer.query("CREATE TABLE p12_native_aggregate_input (v integer)")
            peer.query("INSERT INTO p12_native_aggregate_input VALUES (1),(2),(2)")
            peer.query("CREATE VIEW p12_native_aggregate_view AS "
                       "SELECT shared_native_call(v) FROM p12_native_aggregate_input")
            prepared_sum = b"p12_native_sum_before_rename"
            assert cycle(peer, [parse("SELECT shared_native_call(v) FROM p12_native_aggregate_input",
                                      name=prepared_sum)]) == []
            assert peer.query("SELECT * FROM p12_native_aggregate_view") == [["5"]]
            definition = peer.query("SELECT pg_get_viewdef('p12_native_aggregate_view'::regclass)")[0][0]
            assert "shared_native_call(" in definition.replace('"', ""), definition
            peer.query("ALTER AGGREGATE pg_catalog.count(*) RENAME TO retained_count")
            assert peer.query("SELECT retained_count(*) FROM p12_native_aggregate_input") == [["3"]]
            peer.query("ALTER FUNCTION pg_catalog.row_number() RENAME TO retained_row_number")
            assert peer.query("SELECT retained_row_number() OVER (ORDER BY v) "
                              "FROM (VALUES (1),(2)) s(v) ORDER BY v") == [["1"], ["2"]]
            peer.query("ALTER AGGREGATE pg_catalog.mode(ORDER BY anyelement) RENAME TO retained_mode")
            assert peer.query("SELECT retained_mode() WITHIN GROUP (ORDER BY v) "
                              "FROM p12_native_aggregate_input") == [["2"]]
            for sql, state in (
                ("SELECT retained_count()", "42809"),
                ("SELECT retained_row_number()", "42809"),
                ("SELECT row_number() OVER ()", "42883"),
                ("SELECT retained_mode(v) FROM p12_native_aggregate_input", "42809"),
                ("SELECT v FROM p12_native_aggregate_input GROUP BY shared_native_call(v), v", "42803"),
                ("SELECT sum(v) OVER (ORDER BY v RANGE shared_native_call(v) PRECEDING) "
                 "FROM p12_native_aggregate_input", "42803"),
                ("SELECT shared_native_call(v) FILTER (WHERE 1) FROM p12_native_aggregate_input", "42804"),
            ):
                peer.query("SAVEPOINT renamed_call_error")
                result = cycle(peer, [parse(sql), bind(), execute], with_message=True)
                assert [item[:2] for item in result] == [(b"E", state)], (sql, result)
                peer.query("ROLLBACK TO SAVEPOINT renamed_call_error")
                peer.query("RELEASE SAVEPOINT renamed_call_error")
            peer.query("CREATE TABLE p12_renamed_scalar_default (v float8 DEFAULT shared_native_call(-7::float8))")
            assert peer.query("INSERT INTO p12_renamed_scalar_default DEFAULT VALUES RETURNING v") == [["7"]]
            peer.query("ALTER AGGREGATE pg_catalog.shared_native_call(integer) RENAME TO second_sum_name")
            assert peer.query("SELECT * FROM p12_native_aggregate_view") == [["5"]]
            assert cycle(peer, [bind(statement=prepared_sum), execute]) == [
                (b"D", struct.pack("!Hi", 1, 1) + b"5")
            ]
            definition = peer.query("SELECT pg_get_viewdef('p12_native_aggregate_view'::regclass)")[0][0]
            assert "second_sum_name(" in definition.replace('"', ""), definition
            peer.query("ALTER FUNCTION pg_catalog.lower(text) RENAME TO sum")
            peer.query("CREATE TABLE p12_native_text_input (v text)")
            peer.query("INSERT INTO p12_native_text_input VALUES ('ABC')")
            peer.query("CREATE VIEW p12_native_text_view AS SELECT sum(v) FROM p12_native_text_input")
            assert peer.query("SELECT * FROM p12_native_text_view") == [["abc"]]
            peer.query("ALTER FUNCTION pg_catalog.sum(text) RENAME TO distinct_lower")
            assert peer.query("SELECT * FROM p12_native_text_view") == [["abc"]]
            sql = "CREATE TABLE p12_bad_aggregate_default (v bigint DEFAULT second_sum_name(7::int4))"
            result = cycle(peer, [parse(sql), bind(), execute], with_message=True)
            assert [item[:2] for item in result] == [(b"E", "42803")], (sql, result)
        finally:
            peer.query("ROLLBACK")


def verify_native_replacement_rename(peers):
    for peer in peers:
        identity_sql = "SELECT proname, pronamespace::text FROM pg_proc WHERE oid=1397"
        peer.query("BEGIN")
        try:
            peer.query("CREATE OR REPLACE FUNCTION pg_catalog.abs(integer) RETURNS integer "
                       "LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS 'SELECT $1 + 100'")
            peer.query("ALTER FUNCTION pg_catalog.abs(integer) RENAME TO alias_abs")
            assert peer.query(identity_sql) == [["alias_abs", "11"]]
            assert peer.query("SELECT pg_catalog.alias_abs(7::int4), "
                              "to_regprocedure('pg_catalog.abs(integer)') IS NULL") == [["7", "t"]]
            peer.query("SAVEPOINT rename_move")
            peer.query("ALTER FUNCTION pg_catalog.alias_abs(integer) SET SCHEMA public")
            assert peer.query(identity_sql) == [["alias_abs", "2200"]]
            assert peer.query("SELECT public.alias_abs(8::int4)") == [["8"]]
            peer.query("ROLLBACK TO SAVEPOINT rename_move")
            assert peer.query(identity_sql) == [["alias_abs", "11"]]
        finally:
            peer.query("ROLLBACK")
        assert peer.query(identity_sql) == [["abs", "11"]]


def verify_native_routine_relocation(peers):
    statement = b"p12_native_move"
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for declaration, state, message in (
            ("FUNCTION pg_catalog.sum(integer) RETURNS bigint LANGUAGE sql AS 'SELECT 19::bigint'",
             "42809", "cannot change routine kind"),
            ("FUNCTION pg_catalog.row_number() RETURNS bigint LANGUAGE sql AS 'SELECT 19::bigint'",
             "42809", "cannot change routine kind"),
            ("PROCEDURE pg_catalog.abs(integer) LANGUAGE sql AS 'SELECT 19'",
             "42809", "cannot change routine kind"),
            ("FUNCTION pg_catalog.abs(integer) RETURNS bigint LANGUAGE sql AS 'SELECT 19::bigint'",
             "42P13", "cannot change return type of existing function"),
        ):
            assert cycle(peer, [parse("CREATE OR REPLACE " + declaration), bind(), execute],
                         with_message=True) == [(b"E", state, message)], declaration
        assert peer.query("SELECT pg_catalog.abs(-7::integer), "
                          "to_regprocedure('pg_catalog.abs(integer)')::oid") == [["7", "1397"]]
        [[pid]] = peer.query("SELECT pg_catalog.pg_backend_pid()")
        peer.query("CREATE VIEW p12_native_move_view AS SELECT pg_catalog.pg_backend_pid() AS pid")
        peer.query("CREATE VIEW public.p12_native_intrinsic AS "
                   "SELECT pg_catalog.array_length(ARRAY[3], 1) AS n")
        assert cycle(peer, [parse("SELECT pg_catalog.pg_backend_pid()", name=statement)]) == []
        peer.query("BEGIN")
        try:
            peer.query("SAVEPOINT before_native_move")
            peer.query("ALTER FUNCTION pg_catalog.eqsel(internal, oid, internal, integer) SET SCHEMA public")
            assert peer.query("SELECT pronamespace FROM pg_proc WHERE oid=101") == [["2200"]]
            assert peer.query("SELECT to_regprocedure('public.eqsel(internal,oid,internal,integer)')::oid") == [
                ["101"]
            ]
            peer.query("ALTER FUNCTION pg_catalog.pg_backend_pid() SET SCHEMA public")
            assert peer.query("SELECT public.pg_backend_pid(), pg_backend_pid()") == [[pid, pid]]
            assert peer.query("SELECT pronamespace FROM pg_proc WHERE oid=2026") == [["2200"]]
            for name, state in (("public.pg_backend_pid", "42809"),
                                ("pg_backend_pid", "42809"), ("pg_catalog.pg_backend_pid", "42883")):
                peer.query("SAVEPOINT native_call_kind")
                assert cycle(peer, [parse(f"CALL {name}()"), bind(), execute]) == [(b"E", state)], name
                peer.query("ROLLBACK TO native_call_kind")
                peer.query("RELEASE native_call_kind")
            assert cycle(peer, [parse("SELECT pg_catalog.pg_backend_pid()")]) == [(b"E", "42883")]
            peer.query("ROLLBACK TO before_native_move")
            assert peer.query("SELECT pronamespace FROM pg_proc WHERE oid=101") == [["11"]]
            assert peer.query("SELECT pg_catalog.pg_backend_pid()") == [[pid]]
            peer.query("ALTER FUNCTION pg_catalog.pg_backend_pid() SET SCHEMA public")
            assert peer.query("SELECT pid FROM p12_native_move_view") == [[pid]]
            assert cycle(peer, [bind(statement=statement), execute]) == [
                (b"D", struct.pack("!Hi", 1, len(pid)) + pid.encode())
            ]
            assert peer.query("SELECT refobjid FROM pg_depend WHERE classid=1255 AND objid=2026 "
                              "AND refclassid=2615") == [["2200"]]
            peer.query("SAVEPOINT before_pinned_drop")
            assert cycle(peer, [parse("DROP FUNCTION public.pg_backend_pid()"), bind(), execute]) == [
                (b"E", "2BP01")
            ]
            peer.query("ROLLBACK TO before_pinned_drop")
            peer.query("CREATE FUNCTION pg_catalog.pg_backend_pid() RETURNS integer RETURN -1")
            assert peer.query("SELECT pg_catalog.pg_backend_pid(), public.pg_backend_pid()") == [["-1", pid]]
            assert cycle(peer, [bind(statement=statement), execute]) == [
                (b"D", struct.pack("!Hi", 1, len(pid)) + pid.encode())
            ]
            assert peer.query("SELECT pid FROM p12_native_move_view") == [[pid]]
            [[definition]] = peer.query("SELECT pg_get_viewdef('p12_native_move_view'::regclass)")
            assert peer.query(definition) == [[pid]], definition
            peer.query("ALTER ROUTINE pg_catalog.abs(integer) SET SCHEMA public")
            assert peer.query("SELECT public.abs(-7::integer)") == [["7"]]
            assert peer.query("SELECT public.abs(NULL), public.abs(-2::smallint), "
                              "pg_typeof(pg_catalog.abs(-2))") == [[None, "2", "double precision"]]
            peer.query("SAVEPOINT before_bad_native_call")
            assert cycle(peer, [parse("SELECT public.pg_backend_pid(1)")], with_message=True) == [
                (b"E", "42883", "function public.pg_backend_pid(integer) does not exist")
            ]
            peer.query("ROLLBACK TO before_bad_native_call")
            assert peer.query("SELECT to_regprocedure('pg_catalog.abs(integer)')::oid, "
                              "to_regprocedure('public.abs(integer)')::oid") == [[None, "1397"]]
            peer.query("SAVEPOINT before_later_schema")
            peer.query("CREATE PROCEDURE pg_catalog.abs(OUT result integer) LANGUAGE plpgsql "
                       "AS $$BEGIN result := 3; END$$")
            peer.query("SET LOCAL search_path = public, pg_catalog")
            assert cycle(peer, [parse("DROP ROUTINE abs(integer)"), bind(), execute], with_message=True) == [
                (b"E", "42725", 'routine name "abs" is not unique')
            ]
            peer.query("ROLLBACK TO before_later_schema")
            peer.query("CREATE PROCEDURE public.abs(OUT result integer) LANGUAGE plpgsql "
                       "AS $$BEGIN result := 3; END$$")
            for name in ("public.abs", "abs"):
                peer.query("SAVEPOINT before_ambiguous_drop")
                assert cycle(peer, [parse(f"DROP ROUTINE {name}(integer)"), bind(), execute],
                             with_message=True) == [
                    (b"E", "42725", f'routine name "{name}" is not unique')
                ]
                peer.query("ROLLBACK TO before_ambiguous_drop")
            assert peer.query("SELECT public.abs(-7::integer)") == [["7"]]
            peer.query("ALTER FUNCTION pg_catalog.aclexplode(aclitem[]) SET SCHEMA public")
            declaration = ("(IN a aclitem[], IN b oid, OUT c oid, OUT d text, OUT e boolean) "
                           "LANGUAGE plpgsql AS $$BEGIN c := 1; d := 'a'; e := true; END$$")
            signature = "(aclitem[],oid,oid,text,boolean)"
            peer.query("SAVEPOINT before_later_schema")
            peer.query(f"CREATE PROCEDURE pg_catalog.aclexplode{declaration}")
            peer.query("SET LOCAL search_path = public, pg_catalog")
            assert cycle(peer, [parse(f"DROP ROUTINE aclexplode{signature}"), bind(), execute]) == [(b"E", "2BP01")]
            peer.query("ROLLBACK TO before_later_schema")
            peer.query(f"CREATE PROCEDURE public.aclexplode{declaration}")
            for kind, name in (("PROCEDURE", "aclexplode"), ("ROUTINE", "public.aclexplode")):
                peer.query("SAVEPOINT before_ambiguous_drop")
                assert cycle(peer, [parse(f"DROP {kind} {name}{signature}"), bind(), execute],
                             with_message=True) == [
                    (b"E", "42725", f'{kind.lower()} name "{name}" is not unique')
                ]
                peer.query("ROLLBACK TO before_ambiguous_drop")
            peer.query(f"DROP PROCEDURE public.aclexplode{signature}")
            assert peer.query("SELECT to_regprocedure('public.aclexplode(aclitem[],oid)')::oid, "
                              "to_regprocedure('public.aclexplode(aclitem[])')::oid") == [[None, "1689"]]
            peer.query("CREATE FUNCTION pg_catalog.abs(integer) RETURNS integer RETURN -1")
            peer.query("SET LOCAL search_path = public, pg_catalog")
            assert peer.query("SELECT abs(-7::integer), pg_catalog.abs(-7::integer)") == [["7", "-1"]]
            peer.query("SET LOCAL search_path = pg_catalog, public")
            assert peer.query("SELECT abs(-7::integer), public.abs(-7::integer)") == [["-1", "7"]]
            peer.query("ALTER FUNCTION pg_catalog.array_length(anyarray,integer) SET SCHEMA public")
            peer.query("ALTER FUNCTION pg_catalog.pg_control_checkpoint() SET SCHEMA public")
            [fields] = peer.query("SELECT (public.pg_control_checkpoint()).*")
            assert len(fields) == len(peer.query("SELECT * FROM public.pg_control_checkpoint()")[0])
            peer.query("SET LOCAL search_path = pg_catalog")
            [[definition]] = peer.query("SELECT pg_get_viewdef('public.p12_native_intrinsic'::regclass)")
            assert peer.query(definition) == [["1"]], definition
        finally:
            peer.query("ROLLBACK")
            peer.query("DROP VIEW p12_native_move_view")
            peer.query("DROP VIEW public.p12_native_intrinsic")


def verify_native_aggregate_window_relocation(peers):
    statement = b"p12_bound_sum"
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE VIEW p12_relocated_sum AS "
                   "SELECT pg_catalog.sum(i) AS total FROM (VALUES (1),(2)) v(i)")
        peer.query("CREATE VIEW p12_relocated_window AS SELECT pg_catalog.row_number() OVER () AS rn")
        assert cycle(peer, [parse("SELECT pg_typeof(pg_catalog.sum(1))", name=statement)]) == []
        peer.query("BEGIN")
        try:
            peer.query("ALTER AGGREGATE pg_catalog.sum(integer) SET SCHEMA public")
            peer.query("ALTER AGGREGATE pg_catalog.count(*) SET SCHEMA public")
            peer.query("ALTER AGGREGATE pg_catalog.string_agg(bytea,bytea) SET SCHEMA public")
            peer.query("ALTER FUNCTION pg_catalog.row_number() SET SCHEMA public")
            peer.query("ALTER FUNCTION pg_catalog.generate_series_int4_support(internal) SET SCHEMA public")
            assert peer.query("SELECT public.sum(i) FROM (VALUES (1),(2)) v(i)") == [["3"]]
            assert peer.query("SELECT public.sum(NULL), pg_typeof(public.sum(NULL))") == [[None, "bigint"]]
            assert peer.query("SELECT pg_typeof(pg_catalog.sum(1)), public.count(*)") == [
                ["double precision", "1"]
            ]
            assert peer.query("SELECT pg_catalog.sum(DISTINCT i ORDER BY i) "
                              "FROM (VALUES (1),(1),(2)) v(i)") == [["3"]]
            peer.query("ALTER AGGREGATE pg_catalog.array_agg(anynonarray) SET SCHEMA public")
            peer.query("SAVEPOINT array_agg_unknown")
            assert cycle(peer, [parse("SELECT public.array_agg(NULL)")]) == [(b"E", "42804")]
            peer.query("ROLLBACK TO array_agg_unknown")
            assert peer.query("SELECT pg_typeof(public.string_agg(NULL,NULL))") == [["bytea"]]
            assert peer.query("SELECT public.sum(i) OVER () FROM (VALUES (1),(2)) v(i)") == [
                ["3"], ["3"]
            ]
            assert peer.query("SELECT public.row_number() OVER ()") == [["1"]]
            assert peer.query("SELECT pronamespace FROM pg_proc WHERE oid IN (2108,3100) ORDER BY oid") == [
                ["2200"], ["2200"]
            ]
            assert peer.query("SELECT to_regprocedure('public.generate_series_int4_support(internal)')::oid") == [
                ["3994"]
            ]
            assert peer.query("SELECT prosupport::oid FROM pg_proc WHERE oid=1067") == [["3994"]]
            assert peer.query("SELECT * FROM generate_series(1,2)") == [["1"], ["2"]]
            assert peer.query("SELECT total, pg_typeof(total) FROM p12_relocated_sum") == [["3", "bigint"]]
            assert peer.query("SELECT rn FROM p12_relocated_window") == [["1"]]
            assert cycle(peer, [bind(statement=statement), execute]) == [
                (b"D", struct.pack("!Hi", 1, 6) + b"bigint")
            ]
            peer.query("CREATE FUNCTION pg_catalog.sum(integer) RETURNS bigint RETURN -1")
            assert peer.query("SELECT pg_catalog.sum(1)") == [["-1"]]
            assert peer.query("SELECT total FROM p12_relocated_sum") == [["3"]]
            peer.query("SAVEPOINT old_window_schema")
            assert cycle(peer, [parse("SELECT pg_catalog.row_number() OVER ()")]) == [(b"E", "42883")]
            peer.query("ROLLBACK TO old_window_schema")
            assert cycle(peer, [parse("SELECT public.row_number(1) OVER ()")], with_message=True) == [
                (b"E", "42883", "function public.row_number(integer) does not exist")
            ]
            peer.query("ROLLBACK TO old_window_schema")
            peer.query("SET LOCAL search_path=pg_catalog")
            for name, result in (("p12_relocated_sum", [["3"]]), ("p12_relocated_window", [["1"]])):
                [[definition]] = peer.query(f"SELECT pg_get_viewdef('public.{name}'::regclass)")
                assert peer.query(definition) == result, definition
            peer.query('ALTER AGGREGATE pg_catalog.count("any") SET SCHEMA public')
            peer.query("SAVEPOINT old_count_schema")
            assert cycle(peer, [parse("SELECT pg_catalog.count(*) OVER ()")]) == [(b"E", "42883")]
            peer.query("ROLLBACK TO old_count_schema")
        finally:
            peer.query("ROLLBACK")
            peer.query("DROP VIEW p12_relocated_sum")
            peer.query("DROP VIEW p12_relocated_window")


def verify_type_category_ranking(peers):
    catalogs = [
        {int(oid): (category, preferred)
         for oid, category, preferred in peer.query(
             "SELECT oid, typcategory, typispreferred FROM pg_catalog.pg_type"
         )}
        for peer in peers
    ]
    for metadata in catalogs:
        assert {oid: metadata[oid] for oid in (26, 705, 1560, 1562, 2287)} == {
            26: ("N", "t"), 705: ("X", "f"), 1560: ("V", "f"),
            1562: ("V", "t"), 2287: ("P", "f"),
        }
    if len(catalogs) > 1:
        for oid in set.intersection(*(set(metadata) for metadata in catalogs)):
            expected = catalogs[0][oid]
            assert all(metadata[oid] == expected for metadata in catalogs), oid

    statement = b"type_category_choice"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        messages = cycle(peer, [
            parse("SELECT typcategory, typispreferred FROM pg_catalog.pg_type WHERE oid = $1", (26,)),
            bind((struct.pack("!I", 1562),), (1,), (1,)), execute,
        ])
        assert messages == [(b"D", struct.pack("!HiBiB", 2, 1, ord("V"), 1, 1))], messages
        for name, sql_type, value in (
            ("wire_type_choice", "bit", "fixed"),
            ("wire_type_choice", "varbit", "varying"),
            ("wire_known_type_choice", "integer", "integer"),
            ("wire_known_type_choice", "oid", "oid"),
        ):
            peer.query(
                f"CREATE FUNCTION public.{name}({sql_type}) RETURNS text "
                f"LANGUAGE sql AS $$SELECT '{value}'$$"
            )
        try:
            assert peer.query("SELECT wire_type_choice('101'), wire_type_choice(B'1')") == [["varying", "fixed"]]
            assert peer.query("SELECT wire_known_type_choice(1::smallint)") == [["oid"]]
            messages = cycle(peer, [parse("SELECT wire_type_choice($1)", name=statement), describe],
                             parameter_description=True)
            assert messages[0] == (b"t", struct.pack("!HI", 1, 1562)), messages
            for payload, fmt in ((b"101", 0), (struct.pack("!IB", 3, 0xA0), 1)):
                assert cycle(peer, [bind((payload,), (fmt,), statement=statement), execute]) == [
                    (b"D", struct.pack("!Hi", 1, 7) + b"varying")
                ]
            assert cycle(peer, [frame(b"C", b"S" + statement + b"\0")]) == []
        finally:
            peer.query(
                "DROP FUNCTION public.wire_type_choice(bit), public.wire_type_choice(varbit), "
                "public.wire_known_type_choice(integer), public.wire_known_type_choice(oid)"
            )


def verify_native_scalar_binding(peers):
    for peer in peers:
        assert peer.query("SELECT pg_database_size('postgres') >= 0") == [["t"]]
        peer.query("CREATE VIEW wire_native_ranking AS SELECT 1 AS n")
        try:
            result = cycle(peer, [parse("SELECT pg_get_viewdef('wire_native_ranking', 'true')")],
                           with_message=True)
            assert result == [(b"E", "42725", "function pg_get_viewdef(unknown, unknown) is not unique")], result
            [[definition]] = peer.query("SELECT pg_get_viewdef('wire_native_ranking', true)")
            assert peer.query(definition) == [["1"]], definition
        finally:
            peer.query("DROP VIEW wire_native_ranking")
        peer.query(
            "CREATE FUNCTION public.pg_database_size(integer) RETURNS bigint "
            "LANGUAGE sql AS 'SELECT -1::bigint'"
        )
        try:
            assert peer.query("SELECT pg_database_size(5)") == [["-1"]]
            execute = frame(b"E", bytes(5))
            parsed = parse("SELECT pg_database_size('postgres') >= 0")
            assert cycle(peer, [parsed]) == []
            assert cycle(peer, [bind((), results=(1,)), execute]) == [
                (b"D", struct.pack("!HiB", 1, 1, 1))
            ]
            peer.query(
                "CREATE VIEW wire_native_database_size AS "
                "SELECT pg_database_size('postgres') >= 0 AS valid_size, "
                """jsonb_set('{"a":1}'::jsonb, ARRAY['a'], '2'::jsonb) AS updated, """
                "format('%s-%s', VARIADIC ARRAY['x', 'y']) AS formatted, "
                "jsonb_build_object() AS empty_object, "
                "jsonb_build_array(VARIADIC ARRAY[1, 2]) AS built_array, "
                "width_bucket(2, ARRAY[1, 3]) AS bucket, "
                "set_masklen(inet '192.0.2.129', 25) AS masked"
            )
            peer.query(
                "CREATE FUNCTION public.jsonb_set(jsonb, text[], jsonb, boolean) RETURNS jsonb "
                "LANGUAGE sql AS $$SELECT 'null'::jsonb$$"
            )
            peer.query(
                "CREATE FUNCTION public.set_masklen(inet, integer) RETURNS inet "
                "LANGUAGE sql AS $$SELECT inet '::1'$$"
            )
            peer.query("SET search_path = public, pg_catalog")
            assert peer.query(
                "SELECT jsonb_set('{}'::jsonb, ARRAY['a'], '2'::jsonb, true)"
            ) == [["null"]]
            assert peer.query("SELECT set_masklen(inet '192.0.2.129', 25)") == [["::1"]]
            definition = peer.query(
                "SELECT pg_get_viewdef('wire_native_database_size'::regclass)"
            )[0][0]
            expected = [["t", '{"a": 2}', "x-y", "{}", "[1, 2]", "1", "192.0.2.129/25"]]
            assert peer.query("SELECT * FROM wire_native_database_size") == expected
            assert peer.query(definition) == expected
            peer.query("CREATE VIEW wire_native_unnest AS SELECT unnest(ARRAY[2, 1]) AS n")
            peer.query(
                "CREATE FUNCTION public.unnest(integer[]) RETURNS SETOF integer "
                "LANGUAGE sql AS 'SELECT -1'"
            )
            assert peer.query("SELECT unnest(ARRAY[2, 1])") == [["-1"]]
            assert peer.query("SELECT n FROM wire_native_unnest ORDER BY n") == [["1"], ["2"]]
            definition = peer.query("SELECT pg_get_viewdef('wire_native_unnest'::regclass)")[0][0]
            assert sorted(peer.query(definition)) == [["1"], ["2"]]
        finally:
            peer.query("RESET search_path")
            peer.query("DROP VIEW IF EXISTS wire_native_unnest")
            peer.query("DROP FUNCTION IF EXISTS public.unnest(integer[])")
            peer.query("DROP VIEW IF EXISTS wire_native_database_size")
            peer.query("DROP FUNCTION IF EXISTS public.set_masklen(inet, integer)")
            peer.query("DROP FUNCTION IF EXISTS public.jsonb_set(jsonb, text[], jsonb, boolean)")
            peer.query("DROP FUNCTION public.pg_database_size(integer)")


def verify_extended_empty_query(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, oids in (("", ()), (" ; -- empty", (23,)), ("/* empty */", (705,))):
            peer.socket.sendall(
                parse(sql, oids) + frame(b"D", b"S\0") + bind((b"12",) * len(oids))
                + frame(b"D", b"P\0") + execute + execute + frame(b"S", b"")
            )
            description = struct.pack("!H" + "I" * len(oids), len(oids), *oids)
            for expected in (
                (b"1", b""), (b"t", description), (b"n", b""), (b"2", b""),
                (b"n", b""), (b"I", b""), (b"I", b""), (b"Z", b"I"),
            ):
                assert peer.receive() == expected
        assert cycle(peer, [parse("", (0,)), frame(b"D", b"S\0"), bind((b"12",))],
                     parameter_description=True) == [
            (b"t", struct.pack("!HI", 1, 0)), (b"E", "XX000")
        ]
        assert cycle(peer, [parse("", (999999,)), frame(b"D", b"S\0"), bind((None,))],
                     with_message=True, parameter_description=True) == [
            (b"t", struct.pack("!HI", 1, 999999)),
            (b"E", "XX000", "cache lookup failed for type 999999"),
        ]
        assert cycle(peer, [parse("", (23, 999999)), bind((b"invalid", None))]) == [
            (b"E", "22P02")
        ]
        assert cycle(peer, [parse("", (705,)), bind((b"a\x00b",), (1,))]) == [
            (b"E", "22021")
        ]
        assert cycle(peer, [parse("SELECT 1; SELECT 2")]) == [(b"E", "42601")]
        peer.query("BEGIN")
        try:
            assert cycle(peer, [parse("SELECT 1/0"), bind(), execute]) == [(b"E", "22012")]
            assert cycle(peer, [parse(""), frame(b"D", b"S\0")], parameter_description=True) == [
                (b"t", b"\0\0")
            ]
            assert cycle(peer, [bind()]) == [(b"E", "25P02")]
        finally:
            peer.query("ROLLBACK")
        assert peer.query("SELECT 7") == [["7"]]
        peer.query("SET statement_timeout = '350ms'")
        try:
            peer.socket.sendall(parse("") + bind() + frame(b"H", b""))
            assert peer.receive() == (b"1", b"")
            assert peer.receive() == (b"2", b"")
            peer.socket.sendall(execute)
            # A Flush here could start a fresh deadline on a server that
            # incorrectly cleared the original deadline at empty Execute.
            time.sleep(0.65)
            assert cycle(peer, [parse("SELECT 8"), bind(), execute], with_message=True) == [
                (b"E", "57014", "canceling statement due to statement timeout")
            ]
        finally:
            peer.query("RESET statement_timeout")
        assert peer.query("SELECT 8") == [["8"]]


def verify_routine_deparse_helpers(peers):
    for peer in peers:
        assert peer.query(
            "SELECT oid,proname,obj_description(oid,'pg_proc') FROM pg_proc "
            "WHERE oid IN (3808,6197) ORDER BY oid"
        ) == [["3808", "pg_get_function_arg_default", "function argument default"],
              ["6197", "pg_get_function_sqlbody", "function SQL body"]]
        peer.query("CREATE SEQUENCE wire_deparse_seq")
        peer.query("BEGIN")
        try:
            peer.query(
                "CREATE FUNCTION wire_deparse_defaults(x integer, y int DEFAULT -3, z text DEFAULT NULL, "
                "n numeric DEFAULT 2.50,b bigint DEFAULT 7,c bigint DEFAULT 8::bigint,"
                "d numeric DEFAULT 9::numeric,e integer DEFAULT 2+3) "
                "RETURNS integer LANGUAGE SQL RETURN x"
            )
            routine = (
                "'wire_deparse_defaults(integer,integer,text,numeric,bigint,bigint,numeric,integer)'::regprocedure"
            )
            assert peer.query(f"SELECT pg_get_function_sqlbody({routine})") == [["RETURN x"]]
            assert peer.query(
                f"SELECT pg_get_function_arg_default({routine}, n) "
                "FROM generate_series(-1,9) AS g(n) ORDER BY n"
            ) == [[None], [None], [None], ["'-3'::integer"], ["NULL::text"], ["2.50"], ["7"],
                  ["(8)::bigint"], ["(9)::numeric"], ["(2 + 3)"], [None]]
            described = cycle(
                peer, [parse(f"SELECT pg_get_function_arg_default({routine}, $1)"), frame(b"D", b"S\0")],
                parameter_description=True,
            )
            assert described[0] == (b"t", struct.pack("!HI", 1, 23)), described
            result = cycle(peer, [bind((struct.pack("!i", 4),), formats=(1,), results=(1,)),
                                  frame(b"E", bytes(5))])
            assert result == [(b"D", struct.pack("!Hi", 1, 4) + b"2.50")], result
            assert peer.query(
                "SELECT pg_get_function_arg_default('jsonb_set(jsonb,text[],jsonb,boolean)'::regprocedure,4), "
                "pg_get_function_sqlbody('lower(text)'::regprocedure), "
                "pg_get_function_sqlbody(0),pg_get_function_arg_default(0,1)"
            ) == [["true", None, None, None]]
            peer.query(
                "CREATE FUNCTION wire_deparse_atomic(x integer) RETURNS integer "
                "LANGUAGE SQL BEGIN ATOMIC SELECT x; END"
            )
            atomic = "'wire_deparse_atomic(integer)'::regprocedure"
            body = peer.query(f"SELECT pg_get_function_sqlbody({atomic})")
            assert body == [["BEGIN ATOMIC\n SELECT x AS x;\nEND"]], body
            peer.query(
                "CREATE FUNCTION wire_deparse_positional(x integer) RETURNS integer "
                "LANGUAGE SQL BEGIN ATOMIC SELECT $1; END"
            )
            body = peer.query(
                "SELECT pg_get_function_sqlbody('wire_deparse_positional(integer)'::regprocedure)"
            )
            assert body == [["BEGIN ATOMIC\n SELECT x;\nEND"]], body
            peer.query(
                "CREATE FUNCTION wire_deparse_set(x bigint DEFAULT nextval('wire_deparse_seq')) "
                "RETURNS TABLE (value bigint) LANGUAGE SQL AS 'SELECT $1'"
            )
            set_routine = "'wire_deparse_set(bigint)'::regprocedure"
            assert peer.query(
                f"SELECT pg_get_function_arg_default({set_routine},1) IS NOT NULL, "
                f"pg_get_function_arg_default({set_routine},2), pg_get_function_sqlbody({set_routine})"
            ) == [["t", None, None]]
            assert peer.query("SELECT nextval('wire_deparse_seq')") == [["1"]]
        finally:
            peer.query("ROLLBACK")
            peer.query("DROP SEQUENCE wire_deparse_seq")


def verify_extended_routine_ddl(peers):
    verify_routine_deparse_helpers(peers)
    execute = frame(b"E", bytes(5))
    for peer in peers:
        create = ("CREATE FUNCTION wire_extended_routine(n integer) RETURNS integer "
                  "LANGUAGE SQL IMMUTABLE AS 'SELECT n + 1'")
        drop = "DROP FUNCTION wire_extended_routine(integer)"
        try:
            peer.socket.sendall(
                parse(create) + frame(b"D", b"S\0") + bind() + frame(b"D", b"P\0")
                + execute + frame(b"S", b"")
            )
            for expected in (
                (b"1", b""), (b"t", b"\0\0"), (b"n", b""), (b"2", b""),
                (b"n", b""), (b"C", b"CREATE FUNCTION\0"), (b"Z", b"I"),
            ):
                assert peer.receive() == expected
            assert peer.query("SELECT wire_extended_routine(1)") == [["2"]]
            peer.query("BEGIN")
            try:
                replacement = create.replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION")
                replacement = replacement.replace("n + 1", "n + 2")
                assert cycle(peer, [parse(replacement), bind(), execute]) == []
                assert peer.query("SELECT wire_extended_routine(1)") == [["3"]]
                assert cycle(peer, [parse(drop), bind(), execute]) == []
                assert peer.query(
                    "SELECT to_regprocedure('wire_extended_routine(integer)') IS NULL"
                ) == [["t"]]
            finally:
                peer.query("ROLLBACK")
            assert peer.query("SELECT wire_extended_routine(1)") == [["2"]]
            peer.socket.sendall(parse("DROP ROUTINE wire_extended_routine(integer)")
                                + bind() + execute + frame(b"S", b""))
            for expected in ((b"1", b""), (b"2", b""),
                             (b"C", b"DROP ROUTINE\0"), (b"Z", b"I")):
                assert peer.receive() == expected
            assert peer.query(
                "SELECT to_regprocedure('wire_extended_routine(integer)') IS NULL"
            ) == [["t"]]
            assert cycle(peer, [parse("DROP FUNCTION pg_catalog.lower(text)"), bind(), execute]) == [
                (b"E", "2BP01")
            ]
            for sql, state, message in (
                ("DROP ROUTINE wire_missing_routine", "42883",
                 'could not find a function named "wire_missing_routine"'),
                ("DROP ROUTINE public.wire_missing_routine(integer)", "42883",
                 "function public.wire_missing_routine(integer) does not exist"),
                ("DROP FUNCTION wire_missing_routine", "42883",
                 'could not find a function named "wire_missing_routine"'),
                ("DROP FUNCTION public.wire_missing_routine(integer)", "42883",
                 "function public.wire_missing_routine(integer) does not exist"),
                ("DROP FUNCTION wire_missing_routine(wire_unknown[])", "42704",
                 'type "wire_unknown[]" does not exist'),
                ("DROP ROUTINE wire_missing_routine(public.wire_unknown)", "42704",
                 'type "public.wire_unknown" does not exist'),
                ("DROP ROUTINE wire_missing_routine(wire_no_schema.wire_unknown)", "3F000",
                 'schema "wire_no_schema" does not exist'),
                ("DROP FUNCTION wire_no_schema.wire_missing_routine(wire_unknown)", "42704",
                 'type "wire_unknown" does not exist'),
                ("DROP FUNCTION wire_no_schema.wire_missing_routine(integer)", "3F000",
                 'schema "wire_no_schema" does not exist'),
                ("DROP ROUTINE wire_missing_routine(OUT arg wire_unknown)", "42883",
                 "function wire_missing_routine() does not exist"),
                ("DROP ROUTINE wire_missing_schema.fn()", "3F000",
                 'schema "wire_missing_schema" does not exist'),
                ("DROP ROUTINE pg_catalog.pg_backend_pid()", "2BP01",
                 "cannot drop function pg_backend_pid() because it is required by the database system"),
                ("DROP FUNCTION pg_catalog.sum(integer)", "42809",
                 '"pg_catalog.sum" is an aggregate function'),
                ("DROP ROUTINE pg_catalog.sum(integer)", "2BP01",
                 "cannot drop function sum(integer) because it is required by the database system"),
            ):
                assert cycle(peer, [parse(sql), bind(), execute], with_message=True) == [
                    (b"E", state, message)
                ]
            for sql, command, message in (
                ("DROP ROUTINE IF EXISTS wire_missing_routine", b"DROP ROUTINE",
                 "routine wire_missing_routine() does not exist, skipping"),
                ("DROP FUNCTION IF EXISTS wire_absent", b"DROP FUNCTION",
                 "function wire_absent() does not exist, skipping"),
                ("DROP FUNCTION IF EXISTS wire_absent(integer)", b"DROP FUNCTION",
                 "function wire_absent(pg_catalog.int4) does not exist, skipping"),
                ("DROP FUNCTION IF EXISTS postgres.public.wire_absent(integer)", b"DROP FUNCTION",
                 "function postgres.public.wire_absent(pg_catalog.int4) does not exist, skipping"),
                ("DROP FUNCTION IF EXISTS wire_absent_schema.wire_absent(integer)",
                 b"DROP FUNCTION", 'schema "wire_absent_schema" does not exist, skipping'),
                ('DROP FUNCTION IF EXISTS "Wire""Missing".wire_absent(integer)',
                 b"DROP FUNCTION", 'schema "Wire"Missing" does not exist, skipping'),
                ("DROP FUNCTION IF EXISTS wire_absent(IN arg wire_unknown[2][4])",
                 b"DROP FUNCTION", 'type "wire_unknown[]" does not exist, skipping'),
                ("DROP ROUTINE IF EXISTS wire_absent(public.wire_unknown(8))",
                 b"DROP ROUTINE", 'type "public.wire_unknown" does not exist, skipping'),
                ("DROP ROUTINE IF EXISTS wire_absent(wire_absent_schema.wire_unknown)",
                 b"DROP ROUTINE", 'schema "wire_absent_schema" does not exist, skipping'),
                ("DROP FUNCTION IF EXISTS wire_other_schema.wire_absent(wire_unknown)",
                 b"DROP FUNCTION", 'schema "wire_other_schema" does not exist, skipping'),
                ("DROP FUNCTION IF EXISTS wire_absent(OUT arg wire_unknown)",
                 b"DROP FUNCTION", "function wire_absent() does not exist, skipping"),
                ("DROP FUNCTION IF EXISTS wire_absent(wire_unknown, other_database.pg_catalog.int4)",
                 b"DROP FUNCTION", 'type "wire_unknown" does not exist, skipping'),
                ("DROP FUNCTION IF EXISTS wire_absent(wire_unknown, varchar(0))",
                 b"DROP FUNCTION", 'type "wire_unknown" does not exist, skipping'),
                ("DROP FUNCTION IF EXISTS wire_absent(OUT arg varchar(0))",
                 b"DROP FUNCTION", "function wire_absent() does not exist, skipping"),
                ('DROP ROUTINE IF EXISTS public."Wire Absent"'
                 '(OUT ignored boolean, IN arg int4, character varying(8), integer[], "char",'
                 ' json, "json", jsonb)',
                 b"DROP ROUTINE",
                 "routine public.Wire Absent(int4,pg_catalog.varchar,pg_catalog.int4[],char,"
                 "pg_catalog.json,json,jsonb) does not exist, skipping"),
            ):
                peer.socket.sendall(frame(b"Q", sql.encode() + b"\x00"))
                kind, body = peer.receive()
                assert kind == b"N", (sql, kind, body)
                notice = peer.error_fields(body)
                assert (notice["C"], notice["M"]) == ("00000", message), (sql, notice)
                assert peer.receive() == (b"C", command + b"\x00")
                assert peer.receive() == (b"Z", b"I")
            peer.socket.sendall(b"".join((parse("DROP ROUTINE IF EXISTS wire_absent(wire_unknown)"),
                                          bind(), execute, frame(b"S", b""))))
            assert peer.receive() == (b"1", b"")
            assert peer.receive() == (b"2", b"")
            kind, body = peer.receive()
            assert kind == b"N", (kind, body)
            notice = peer.error_fields(body)
            assert (notice["C"], notice["M"]) == (
                "00000", 'type "wire_unknown" does not exist, skipping'
            )
            assert peer.receive() == (b"C", b"DROP ROUTINE\0")
            assert peer.receive() == (b"Z", b"I")
            peer.query("CREATE FUNCTION wire_notice_present() RETURNS int LANGUAGE SQL AS 'SELECT 1'")
            peer.socket.sendall(frame(
                b"Q", b"DROP FUNCTION IF EXISTS wire_absent(integer), wire_notice_present(), "
                b"wire_other_absent(wire_unknown)\x00"
            ))
            for message in (
                "function wire_absent(pg_catalog.int4) does not exist, skipping",
                'type "wire_unknown" does not exist, skipping',
            ):
                kind, body = peer.receive()
                assert kind == b"N", (kind, body)
                notice = peer.error_fields(body)
                assert (notice["C"], notice["M"]) == ("00000", message)
            assert peer.receive() == (b"C", b"DROP FUNCTION\0")
            assert peer.receive() == (b"Z", b"I")
            assert peer.query("SELECT to_regprocedure('wire_notice_present()') IS NULL") == [["t"]]
            for sql, state in (
                ("DROP FUNCTION IF EXISTS wire_absent(wire_unknown[)", "42601"),
                ("DROP FUNCTION IF EXISTS wire_absent(a.b.c.d)", "42601"),
                ("DROP FUNCTION IF EXISTS wire_absent(other_database.pg_catalog.int4, wire_unknown)",
                 "0A000"),
                ("DROP FUNCTION IF EXISTS wire_other_schema.wire_absent(other_database.pg_catalog.int4)",
                 "0A000"),
                ("DROP FUNCTION IF EXISTS wire_absent(varchar(0), wire_unknown)", "22023"),
                ("DROP FUNCTION IF EXISTS wire_absent(wire_unknown, float(0))", "22023"),
            ):
                assert cycle(peer, [parse(sql), bind(), execute]) == [(b"E", state)]
            peer.query("BEGIN READ ONLY")
            try:
                assert cycle(peer, [parse("DROP ROUTINE IF EXISTS wire_missing_routine"),
                                    bind(), execute], with_message=True) == [
                    (b"E", "25006", "cannot execute DROP ROUTINE in a read-only transaction")
                ]
            finally:
                peer.query("ROLLBACK")
            assert peer.query("SELECT lower('RECOVERED')") == [["recovered"]]
        finally:
            peer.query("DROP FUNCTION IF EXISTS wire_extended_routine(integer)")


def verify_routine_savepoint(peers):
    execute = frame(b"E", bytes(5))
    name = b"routine_savepoint_call"
    for peer in peers:
        peer.query(
            "CREATE FUNCTION wire_routine_savepoint() RETURNS integer "
            "LANGUAGE SQL AS 'SELECT 1'"
        )
        try:
            peer.query("BEGIN")
            peer.query("COMMENT ON FUNCTION wire_routine_savepoint() IS 'outer'")
            assert cycle(peer, [parse("SELECT wire_routine_savepoint()", name=name)]) == []

            def expect_call(value):
                assert cycle(peer, [bind(statement=name), execute]) == [
                    (b"D", struct.pack("!Hi", 1, 1) + str(value).encode("ascii"))
                ]

            peer.query("SAVEPOINT routine_change")
            peer.query(
                "CREATE OR REPLACE FUNCTION wire_routine_savepoint() RETURNS integer "
                "LANGUAGE SQL AS 'SELECT 2'"
            )
            peer.query("COMMENT ON ROUTINE wire_routine_savepoint() IS 'inner'")
            expect_call(2)
            peer.query("SAVEPOINT routine_drop")
            peer.query("DROP ROUTINE wire_routine_savepoint()")
            assert peer.query("SELECT to_regprocedure('wire_routine_savepoint()') IS NULL") == [["t"]]
            peer.query("ROLLBACK TO SAVEPOINT routine_drop")
            expect_call(2)
            peer.query("ROLLBACK TO SAVEPOINT routine_change")
            expect_call(1)
            assert peer.query(
                "SELECT obj_description('wire_routine_savepoint()'::regprocedure::oid, 'pg_proc')"
            ) == [["outer"]]
            peer.query("ALTER ROUTINE wire_routine_savepoint() RENAME TO wire_routine_savepoint_moved")
            peer.query("ROLLBACK TO SAVEPOINT routine_change")
            expect_call(1)
            try:
                peer.query(
                    "CREATE FUNCTION wire_routine_savepoint() RETURNS integer "
                    "LANGUAGE SQL AS 'SELECT 99'"
                )
            except WireError as error:
                assert error.sqlstate == "42723", error
            else:
                raise AssertionError("duplicate routine creation succeeded")
            peer.query("ROLLBACK TO SAVEPOINT routine_change")
            peer.query(
                "CREATE OR REPLACE FUNCTION wire_routine_savepoint() RETURNS integer "
                "LANGUAGE SQL AS 'SELECT 3'"
            )
            peer.query("RELEASE SAVEPOINT routine_change")
            peer.query("COMMIT")
            expect_call(3)

            peer.query("BEGIN")
            peer.query("SAVEPOINT routine_new")
            peer.query("DROP ROUTINE wire_routine_savepoint()")
            peer.query(
                "CREATE FUNCTION wire_routine_savepoint_moved() RETURNS integer "
                "LANGUAGE SQL AS 'SELECT 99'"
            )
            peer.query("ROLLBACK TO SAVEPOINT routine_new")
            assert peer.query(
                "SELECT to_regprocedure('wire_routine_savepoint_moved()') IS NULL"
            ) == [["t"]]
            peer.query("COMMIT")
            expect_call(3)
        finally:
            peer.query("ROLLBACK")
            peer.query("DROP FUNCTION IF EXISTS wire_routine_savepoint()")
            peer.query("DROP FUNCTION IF EXISTS wire_routine_savepoint_moved()")


def verify_routine_cascade_releases_gates(owner, table, routine, index_name):
    port = owner.socket.getpeername()[1]
    with contextlib.closing(RawConnection(port, "routine-cascade-waiter")) as waiter:
        [[pid]] = waiter.query("SELECT pg_backend_pid()")
        waiter.query("SET statement_timeout = '10s'")
        owner.query("BEGIN")
        owner.query("SAVEPOINT drop_gate")
        owner.query(f"DROP ROUTINE {routine}(integer) CASCADE")
        with ThreadPoolExecutor(max_workers=1) as pool:
            result = pool.submit(waiter.query, f"CREATE INDEX {index_name}_peer ON {table} (id)")
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                status = owner.query(f"SELECT wait_event_type FROM pg_stat_activity WHERE pid = {pid}")
                if status == [["Lock"]]:
                    break
                assert not result.done(), ("index build completed without waiting", result.result())
                time.sleep(0.02)
            else:
                raise AssertionError("index build did not reach the relation lock wait")
            owner.query("ROLLBACK TO SAVEPOINT drop_gate")
            result.result(timeout=5)
        assert owner.query(f"SELECT to_regclass('{index_name}') IS NOT NULL") == [["t"]]
        owner.query("COMMIT")
        assert waiter.query(f"SELECT to_regclass('{index_name}_peer') IS NOT NULL") == [["t"]]


def verify_routine_savepoint_index_cascade(peers):
    index_name = "wire_savepoint_idx"
    routine = "wire_savepoint_idx_fn"
    table = "wire_savepoint_idx_input"
    for peer in peers:
        peer.query(f"CREATE TABLE {table}(id integer)")
        peer.query(
            f"CREATE FUNCTION {routine}(integer) RETURNS integer "
            "LANGUAGE SQL IMMUTABLE RETURN $1 + 1"
        )
        try:
            peer.query(f"INSERT INTO {table} VALUES (1), (2)")
            peer.query("BEGIN")
            peer.query(f"CREATE INDEX {index_name} ON {table} ({routine}(id))")
            peer.query("SAVEPOINT before_drop")
            peer.query(f"DROP ROUTINE {routine}(integer) CASCADE")
            assert peer.query(f"SELECT to_regclass('{index_name}') IS NULL") == [["t"]]
            peer.query("SAVEPOINT after_drop")
            peer.query("ROLLBACK TO SAVEPOINT after_drop")
            assert peer.query(f"SELECT to_regclass('{index_name}') IS NULL") == [["t"]]
            peer.query("ROLLBACK TO SAVEPOINT before_drop")
            assert peer.query(f"SELECT to_regclass('{index_name}') IS NOT NULL") == [["t"]]
            assert peer.query(f"SELECT id FROM {table} WHERE {routine}(id) = 2") == [["1"]]
            peer.query("COMMIT")
            verify_routine_cascade_releases_gates(peer, table, routine, index_name)

            peer.query("BEGIN")
            peer.query(f"CREATE INDEX {index_name}_second ON {table} ({routine}(id))")
            peer.query("SAVEPOINT before_drop")
            peer.query(f"DROP ROUTINE {routine}(integer) CASCADE")
            peer.query("COMMIT")
            assert peer.query(
                f"SELECT to_regclass('{index_name}') IS NULL, "
                f"to_regclass('{index_name}_second') IS NULL, "
                f"to_regprocedure('{routine}(integer)') IS NULL"
            ) == [["t", "t", "t"]]
            assert peer.query(f"SELECT id FROM {table} ORDER BY id") == [["1"], ["2"]]
        finally:
            peer.query("ROLLBACK")
            peer.query(f"DROP TABLE {table}")
            peer.query(f"DROP ROUTINE IF EXISTS {routine}(integer)")


def verify_terminal_cursor_text_projection(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query(
            "CREATE TABLE wire_terminal_text (id integer PRIMARY KEY, payload varchar(127), note text)"
        )
        try:
            peer.query("ALTER TABLE wire_terminal_text ALTER COLUMN note SET STORAGE EXTERNAL")
            wide = "猫🙂" * 800
            peer.query(
                "INSERT INTO wire_terminal_text VALUES "
                f"(1, '猫🙂', '{wide}'), (2, 'é', ''), (3, '', NULL), (4, NULL, 'plain')"
            )
            peer.query("ANALYZE wire_terminal_text")
            peer.query("BEGIN")
            peer.query(
                "DECLARE terminal_direct NO SCROLL CURSOR FOR "
                "SELECT id, payload, note FROM wire_terminal_text WHERE id >= 1 ORDER BY id"
            )

            def row(id_, payload, note):
                fields = (struct.pack("!i", id_), payload, note)
                return struct.pack("!H", len(fields)) + b"".join(
                    struct.pack("!i", -1) if field is None
                    else struct.pack("!i", len(field)) + field
                    for field in fields
                )

            assert cycle(peer, [parse("FETCH ALL FROM terminal_direct"),
                                bind(results=(1, 0, 1)), execute]) == [
                (b"D", row(1, "猫🙂".encode(), wide.encode())),
                (b"D", row(2, "é".encode(), b"")),
                (b"D", row(3, b"", None)),
                (b"D", row(4, None, b"plain")),
            ]
            peer.query(
                "DECLARE terminal_expression NO SCROLL CURSOR FOR "
                "SELECT payload AS shown, length(payload) FROM wire_terminal_text "
                "WHERE id < 3 ORDER BY id"
            )
            assert peer.query("FETCH ALL FROM terminal_expression") == [["猫🙂", "2"], ["é", "1"]]
            peer.query(
                "DECLARE terminal_filter NO SCROLL CURSOR FOR "
                "SELECT payload FROM wire_terminal_text WHERE payload = '猫🙂'"
            )
            assert peer.query("FETCH ALL FROM terminal_filter") == [["猫🙂"]]
            peer.query(
                "DECLARE terminal_sort NO SCROLL CURSOR FOR "
                "SELECT payload AS shown FROM wire_terminal_text ORDER BY shown"
            )
            assert peer.query("FETCH ALL FROM terminal_sort") == [[""], ["é"], ["猫🙂"], [None]]
            peer.query(
                "CREATE FUNCTION wire_terminal_length() RETURNS integer LANGUAGE SQL STABLE "
                "AS 'SELECT length(payload) FROM wire_terminal_text WHERE id = 1'"
            )
            peer.query(
                "DECLARE terminal_routine NO SCROLL CURSOR FOR "
                "SELECT payload, wire_terminal_length() FROM wire_terminal_text WHERE id = 2"
            )
            assert peer.query("FETCH ALL FROM terminal_routine") == [["é", "2"]]
            peer.query("DROP FUNCTION wire_terminal_length()")
            peer.query("COMMIT")
        finally:
            peer.query("ROLLBACK")
            peer.query("DROP TABLE wire_terminal_text")


def verify_spilled_binary_fetch_runs(peers):
    execute = frame(b"E", bytes(5))
    execute_slice = frame(b"E", b"\0" + struct.pack("!I", 17))
    wide = "猫🙂" * 180
    oversized = "猫🙂" * 600
    narrow = "é" * 127
    expected = []
    for number in range(1, 1101):
        if number % 29 == 0:
            field = struct.pack("!i", -1)
        else:
            if number % 41 == 0:
                value = oversized.encode()
            elif number % 11 == 0:
                value = wide.encode()
            else:
                value = (narrow + str(number)).encode()
            field = struct.pack("!i", len(value)) + value
        expected.append((b"D", b"\0\1" + field))

    for peer in peers:
        peer.query("CREATE TABLE wire_fetch_runs (id integer PRIMARY KEY, payload text)")
        try:
            peer.query(
                "INSERT INTO wire_fetch_runs SELECT id, CASE "
                f"WHEN id % 29 = 0 THEN NULL WHEN id % 41 = 0 THEN '{oversized}' "
                f"WHEN id % 11 = 0 THEN '{wide}' "
                f"ELSE '{narrow}' || id::text END FROM generate_series(1,1100) AS s(id)"
            )
            peer.query("ANALYZE wire_fetch_runs")
            peer.query("BEGIN")
            peer.query("SET LOCAL work_mem = '64kB'")
            for sliced in (False, True):
                peer.query(
                    "DECLARE run_cursor NO SCROLL CURSOR FOR "
                    "SELECT payload FROM wire_fetch_runs WHERE id >= 1 ORDER BY id"
                )
                fetch = [parse("FETCH ALL FROM run_cursor"), bind(results=(1,))]
                if sliced:
                    assert cycle(peer, [*fetch, execute_slice], portal_control=True) == [
                        *expected[:17], (b"s", b"")
                    ]
                    assert cycle(peer, [execute], portal_control=True) == [
                        *expected[17:], (b"C", b"FETCH 1083\0")
                    ]
                else:
                    assert cycle(peer, [*fetch, execute], portal_control=True) == [
                        *expected, (b"C", b"FETCH 1100\0")
                    ]
                assert peer.query("FETCH NEXT FROM run_cursor") == []
                peer.query("CLOSE run_cursor")

            peer.query("SET LOCAL temp_file_limit = 0")
            peer.query(
                "DECLARE run_cursor NO SCROLL CURSOR FOR "
                "SELECT payload FROM wire_fetch_runs WHERE id >= 1 ORDER BY id"
            )
            assert cycle(peer, [parse("FETCH ALL FROM run_cursor"), bind(results=(1,)),
                                execute]) == [(b"E", "53400")]
        finally:
            peer.query("ROLLBACK")
            peer.query("DROP TABLE wire_fetch_runs")


def verify_regprocedure_signature_limit(peers):
    arguments = ",".join(["int"] * 100)
    for peer in peers:
        peer.query(f"CREATE FUNCTION wire_signature_limit({arguments}) RETURNS int RETURN 1")
        try:
            signature = f"wire_signature_limit({arguments})"
            assert peer.query(f"SELECT to_regprocedure('{signature}') IS NOT NULL") == [["t"]]
            oversized = f"wire_signature_limit({arguments},int)"
            assert peer.query(f"SELECT to_regprocedure('{oversized}') IS NULL") == [["t"]]
            result = cycle(peer, [parse(f"SELECT '{oversized}'::regprocedure"), bind(), frame(b"E", bytes(5))])
            assert result == [(b"E", "54023")], result
            for clause in ("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION"):
                try:
                    peer.query(f"{clause} {oversized} RETURNS int RETURN 2")
                except WireError as error:
                    assert error.sqlstate == "54023", error
                else:
                    raise AssertionError(f"{clause} accepted a 101-argument signature")
            inputs = ",".join(["1"] * 100)
            assert peer.query(f"SELECT wire_signature_limit({inputs})") == [["1"]]
            assert peer.query(f"SELECT GREATEST({inputs},2), COALESCE({inputs},2)") == [["2", "1"]]
            for sql, sqlstate in (
                (f"SELECT wire_signature_limit({inputs},1)", "54023"),
                (f"SELECT * FROM wire_signature_limit({inputs},extra => 1)", "54023"),
                (f"SELECT wire_signature_limit({inputs.removesuffix(',1')},extra => 1,extra => 2)", "54023"),
                (f"SELECT sum({inputs},1)", "54023"),
                (f"SELECT sum({inputs},1) OVER ()", "54023"),
                (f"SELECT wire_signature_limit({inputs},missing_column)", "42703"),
                (f"SELECT sum({inputs},1) FILTER (WHERE missing_column)", "42703"),
            ):
                result = cycle(peer, [parse(sql), bind(), frame(b"E", bytes(5))])
                assert result == [(b"E", sqlstate)], (sql, result)
        finally:
            peer.query(f"DROP FUNCTION wire_signature_limit({arguments})")


def verify_exact_native_regprocedure_lookup(peers):
    for peer in peers:
        peer.query(
            "CREATE FUNCTION public.lower(text) RETURNS text "
            "LANGUAGE sql IMMUTABLE AS 'SELECT $1'"
        )
        try:
            query = (
                "SELECT to_regprocedure('lower(text)')::oid "
                "= 870::oid"
            )
            assert peer.query(query) == [["t"]]
            for name in ("lower(text)", 'pg_catalog.pg_typeof("any")'):
                try:
                    peer.query(f"DROP FUNCTION {name}")
                except WireError as error:
                    assert error.sqlstate == "2BP01", (name, error)
                else:
                    raise AssertionError(f"unexpectedly dropped {name}")
            stored_oid = int(peer.query("SELECT to_regprocedure('public.lower(text)')::oid")[0][0])
            visibility = (
                "SELECT pg_function_is_visible(870::oid), "
                f"pg_function_is_visible({stored_oid}::oid), "
                "('870'::regprocedure)::text"
            )
            assert peer.query(visibility) == [["t", "f", "lower(text)"]]
            assert peer.query(
                "SELECT pg_function_is_visible(0::oid), ('0'::regprocedure)::text"
            ) == [[None, "-"]]
            assert peer.query(
                """SELECT to_regprocedure('pg_catalog.pg_typeof("any")')::oid"""
            ) == [["1619"]]
            assert peer.query(
                "SELECT to_regprocedure('generate_series(integer,integer)')::oid "
                "= to_regprocedure('pg_catalog.generate_series(int4,int4)')::oid"
            ) == [["t"]]
            peer.query("SET search_path = public, pg_catalog")
            assert peer.query(query) == [["f"]]
            assert peer.query(visibility) == [["f", "t", "pg_catalog.lower(text)"]]
            assert peer.query(
                "SELECT to_regprocedure('lower(text)')::oid "
                "= to_regprocedure('public.lower(text)')::oid"
            ) == [["t"]]
            peer.query("BEGIN")
            try:
                peer.query("DROP FUNCTION lower(text)")
                assert peer.query(query) == [["t"]]
                assert peer.query(visibility) == [["t", None, "lower(text)"]]
                peer.query(
                    "CREATE FUNCTION public.wire_private_regprocedure() RETURNS integer "
                    "LANGUAGE sql AS 'SELECT 1'"
                )
                assert peer.query(
                    "SELECT to_regprocedure('public.wire_private_regprocedure()') IS NOT NULL"
                ) == [["t"]]
            finally:
                peer.query("ROLLBACK")
            assert peer.query(query) == [["f"]]
            assert peer.query(
                "SELECT to_regprocedure('public.wire_private_regprocedure()') IS NULL"
            ) == [["t"]]
            replace = (
                "CREATE OR REPLACE FUNCTION public.wire_private_regprocedure(n integer DEFAULT {}) "
                "RETURNS integer LANGUAGE sql AS 'SELECT n'"
            )
            peer.query(replace.format(1))
            replaced_oid = int(peer.query(
                "SELECT to_regprocedure('public.wire_private_regprocedure(integer)')::oid"
            )[0][0])
            arguments = f"SELECT pg_get_function_arguments({replaced_oid}::oid)"
            assert peer.query(arguments) == [["n integer DEFAULT 1"]]
            peer.query(replace.format(2))
            assert peer.query(arguments) == [["n integer DEFAULT 2"]]
            peer.query("DROP FUNCTION public.wire_private_regprocedure(integer)")
            peer.query(replace.format(3))
            assert peer.query(f"SELECT pg_function_is_visible({replaced_oid}::oid)") == [[None]]
        finally:
            peer.query("RESET search_path")
            peer.query("DROP FUNCTION IF EXISTS public.wire_private_regprocedure(integer)")
            peer.query("DROP FUNCTION public.lower(text)")


def verify_routine_name_lookup_and_ddl(peers):
    for peer in peers:
        peer.query("BEGIN")
        try:
            peer.query("SET LOCAL search_path = public, pg_catalog")
            peer.query(
                "CREATE FUNCTION public.pg_backend_pid() RETURNS integer "
                "LANGUAGE sql AS 'SELECT 42'"
            )
            assert peer.query(
                "SELECT to_regproc('pg_backend_pid')::oid = "
                "'public.pg_backend_pid()'::regprocedure::oid"
            ) == [["t"]]
            peer.query("DROP ROUTINE pg_backend_pid")
            assert peer.query(
                "SELECT to_regproc('pg_backend_pid')::oid = "
                "'pg_catalog.pg_backend_pid()'::regprocedure::oid"
            ) == [["t"]]
            peer.query(
                "CREATE FUNCTION public.pg_backend_pid() RETURNS integer "
                "LANGUAGE sql AS 'SELECT 42'"
            )
            peer.query(
                "CREATE FUNCTION public.pg_backend_pid(integer) RETURNS integer "
                "LANGUAGE sql AS 'SELECT $1'"
            )
            assert peer.query("SELECT to_regproc('pg_backend_pid') IS NULL") == [["t"]]
            try:
                peer.query("DROP ROUTINE pg_backend_pid")
            except WireError as error:
                assert error.sqlstate == "42725", error
                assert str(error).endswith('routine name "pg_backend_pid" is not unique'), error
            else:
                raise AssertionError("ambiguous DROP ROUTINE succeeded")
        finally:
            peer.query("ROLLBACK")


def verify_native_signature_index_volatility(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_native_volatility(ts timestamp, tz timetz)")
        try:
            peer.query(
                "CREATE INDEX wire_native_ts_idx ON wire_native_volatility (timezone('UTC'::text, ts))"
            )
            try:
                peer.query(
                    "CREATE INDEX wire_native_tz_idx ON wire_native_volatility "
                    "(timezone('UTC'::text, tz))"
                )
            except WireError as error:
                assert error.sqlstate == "42P17", error
            else:
                raise AssertionError("stable timezone overload was accepted in an index")
        finally:
            peer.query("DROP TABLE wire_native_volatility")


def verify_time_btree_support(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT time_cmp(time '00:01', time '00:02'), "
            "time_eq(time '24:00', time '00:00'), "
            "in_range(time '23:55', time '23:50', interval '20 minutes', false, true), "
            "in_range(time '23:55', time '23:50', interval '20 minutes', false, false), "
            "in_range(time '00:01', time '00:10', interval '20 minutes', true, false), "
            "in_range(time '12:00', time '11:59', interval '-2 days +00:01:00', false, true), "
            "in_range(time '12:00', time '11:59', NULL::interval, false, true)"
        ) == [["-1", "f", "t", "f", "t", "t", None]]
        invalid = (
            "SELECT in_range(time '12:00', time '11:59', interval '1 day -00:01:00', false, true)"
        )
        assert cycle(peer, [parse(invalid), bind(), execute]) == [(b"E", "22013")]


def verify_timetz_btree_support(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT timetz_cmp('10:00+02'::timetz, '09:00+01'::timetz), "
            "timetz_eq('10:00+02'::timetz, '09:00+01'::timetz), "
            "in_range('10:00+02'::timetz, '09:00+01'::timetz, interval '1 day', false, true), "
            "in_range('10:00+02'::timetz, '09:00+01'::timetz, interval '1 day', false, false), "
            "in_range('00:00+00'::timetz, '01:00+00'::timetz, interval '2 hours', true, true)"
        ) == [["-1", "f", "t", "f", "f"]]
        query = "SELECT in_range('00:00+00'::timetz, '01:00-03'::timetz, $1::interval, false, true)"
        assert cycle(peer, [parse(query)]) == []
        largest_local_bound = (1 << 63) - 1 - 3600000000
        for offset, expected in ((largest_local_bound, 0), (largest_local_bound + 1, 1)):
            payload = struct.pack("!qii", offset, 0, 0)
            assert cycle(peer, [bind((payload,), formats=(1,), results=(1,)), execute]) == [
                (b"D", struct.pack("!HiB", 1, 1, expected))
            ]
        assert cycle(peer, [bind((struct.pack("!qii", -1, 1, 0),), formats=(1,)), execute]) == [
            (b"E", "22013")
        ]


def verify_jsonb_btree_support(peers):
    for peer in peers:
        assert peer.query(
            """SELECT jsonb_cmp('{"b":2,"a":1}'::jsonb, '{"a":1,"b":2}'::jsonb), """
            "jsonb_eq('1.0'::jsonb, '1'::jsonb), "
            "jsonb_cmp('null'::jsonb, 'true'::jsonb), "
            "jsonb_lt('[1,2]'::jsonb, '[1,3]'::jsonb), "
            "jsonb_cmp(NULL::jsonb, 'null'::jsonb)"
        ) == [["0", "t", "-1", "t", None]]
        # C-collation string comparison can return libc memcmp's raw magnitude.
        assert peer.query(
            """SELECT jsonb_cmp('"a"'::jsonb, '"z"'::jsonb) < 0, """
            """jsonb_cmp('"é"'::jsonb, '"ê"'::jsonb) < 0, """
            """jsonb_cmp('"é"'::jsonb, '"a"'::jsonb) > 0, """
            """jsonb_cmp('{"a":1}'::jsonb, '{"z":1}'::jsonb) < 0, """
            """jsonb_cmp('"a"'::jsonb, '"ab"'::jsonb) < 0"""
        ) == [["t", "t", "t", "t", "t"]]
        assert peer.query(
            "SELECT count(*) FROM pg_proc WHERE oid BETWEEN 4038 AND 4044 AND NOT proleakproof"
        ) == [["7"]]


def verify_array_btree_support(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT btarraycmp(ARRAY[2], ARRAY[1, 200]), "
            "btarraycmp(ARRAY[1], ARRAY[[[1]]]), "
            "btarraycmp('[0:1]={1,2}'::integer[], ARRAY[1,2]), "
            "array_eq('[0:1]={1,2}'::integer[], ARRAY[1,2]), "
            "btarraycmp(ARRAY[NULL::integer], ARRAY[9]), "
            "array_eq(ARRAY[NULL::integer], ARRAY[NULL::integer]), "
            "btarraycmp(ARRAY[1], '{2}'), "
            "btarraycmp('1 99'::oidvector, '2'::oidvector), "
            "btarraycmp(ARRAY[1], NULL::integer[])"
        ) == [["1", "-1", "-1", "f", "1", "t", "-1", "-1", None]]
        query = "SELECT btarraycmp($1, ARRAY[2])"
        assert cycle(peer, [parse(query, (705,)), frame(b"D", b"S\x00")], parameter_description=True)[0] == (
            b"t", struct.pack("!HI", 1, 1007)
        )
        assert cycle(peer, [bind((b"{1}",), results=(1,)), execute]) == [
            (b"D", struct.pack("!Hii", 1, 4, -1))
        ]
        assert cycle(peer, [parse("SELECT btarraycmp(ARRAY[1],ARRAY[1::smallint])")]) == [
            (b"E", "42883")
        ]
        assert cycle(peer, [parse("SELECT btarraycmp($1,$2)")]) == [(b"E", "42804")]
        assert cycle(peer, [parse("SELECT btarraycmp(DISTINCT $1,$2)")]) == [(b"E", "42809")]
        assert cycle(peer, [parse(
            """SELECT array_eq(ARRAY['a'] COLLATE "C", ARRAY['a'] COLLATE "POSIX")"""
        )]) == [(b"E", "42P21")]
        assert cycle(peer, [parse("SELECT btarraycmp(ARRAY['1'::xid], ARRAY['2'::xid])"),
                            bind(), execute]) == [(b"E", "42883")]
        for expression in (
            "ARRAY['1'::xid] < ARRAY['2'::xid]",
            "'{}'::xid[] >= '{}'::xid[]",
            "ARRAY[NULL::xid] <= ARRAY[NULL::xid]",
            "array_gt(ARRAY['2'::xid], ARRAY['1'::xid])",
            "ROW(0, ARRAY['1'::xid]) < ROW(0, ARRAY['2'::xid])",
            "ROW(NULL::xid[], 1)::record < ROW(NULL::xid[], 2)::record",
        ):
            assert cycle(peer, [parse(f"SELECT {expression}"), bind(), execute]) == [
                (b"E", "42883")
            ]
        assert peer.query(
            "SELECT ARRAY['1'::xid] = ARRAY['1'::xid], "
            "ARRAY['1'::xid] <> ARRAY['2'::xid], "
            "NULL::xid[] < ARRAY['2'::xid], "
            "ROW(0, ARRAY['1'::xid]) < ROW(1, ARRAY['2'::xid]), "
            "ROW(0, NULL::xid[]) < ROW(0, ARRAY['2'::xid])"
        ) == [["t", "t", None, "t", None]]
        for query in (
            "SELECT ARRAY['1'::xid] WHERE false ORDER BY 1",
            "SELECT ARRAY['1'::xid] UNION ALL SELECT ARRAY['2'::xid] ORDER BY 1",
            "SELECT row_number() OVER (ORDER BY ARRAY['1'::xid])",
            "SELECT count(1 ORDER BY ARRAY['1'::xid]) WHERE false",
            "SELECT count(DISTINCT ARRAY['1'::xid]) WHERE false",
            "SELECT count(1 ORDER BY '1'::xid USING <) WHERE false",
        ):
            assert cycle(peer, [parse(query)]) == [(b"E", "42883")]
        assert cycle(peer, [parse("SELECT count(1 ORDER BY ARRAY['1'::xid] USING =)")]) == [
            (b"E", "42809")
        ]
        assert peer.query("SELECT count(1 ORDER BY ARRAY['1'::xid] USING <) WHERE false") == [["0"]]
        for argument in ("1 ORDER BY x USING <", "DISTINCT x ORDER BY x USING <"):
            query = f"SELECT count({argument}) FROM (VALUES (ARRAY['1'::xid]), (ARRAY['2'::xid])) s(x)"
            assert cycle(peer, [parse(query), bind(), execute]) == [(b"E", "42883")]
        assert peer.query(
            "SELECT count(*) FROM pg_proc WHERE oid IN (382,390,391,392,393,396,744) "
            "AND NOT proleakproof"
        ) == [["7"]]
        assert peer.query(
            "SELECT array_eq(ARRAY[ROW(1)], ARRAY[ROW('x'::text),ROW('y'::text)]), "
            "ARRAY[ROW(1)] = ARRAY[ROW('x'::text),ROW('y'::text)], "
            "ARRAY[ROW(1)] <> ARRAY[ROW('x'::text),ROW('y'::text)], "
            "array_eq(ARRAY[ROW('1'::xid)], ARRAY[ROW('1'::xid)]), "
            "ARRAY[ROW('1'::xid)] = ARRAY[ROW('1'::xid)], "
            "ARRAY[ROW('1'::xid)] <> ARRAY[ROW('2'::xid)]"
        ) == [["f", "f", "t", "t", "t", "t"]]
        for left, right, expected in (
            ("ARRAY['x'::text]", "ARRAY['x'::text, 'y']", ["f", "t", "t"]),
            ("ARRAY[NULL::text]", "ARRAY['x'::text]", ["f", "t", "t"]),
            ("ARRAY[NULL::text]", "ARRAY[NULL::text]", ["t", "f", "f"]),
        ):
            source = f'''FROM (SELECT {left} COLLATE "POSIX" AS a,
                                      {right} COLLATE "C" AS b) AS s'''
            assert peer.query(f"SELECT a = b, a <> b, a IS DISTINCT FROM b {source}") == [expected]
            assert peer.query(f"SELECT array_eq(a,b), array_ne(a,b) {source}") == [expected[:2]]
        source = '''FROM (SELECT ARRAY['x'::text] COLLATE "POSIX" AS a,
                                 ARRAY['x'::text] COLLATE "C" AS b) AS s'''
        for expression in ("a = b", "a <> b", "a IS DISTINCT FROM b", "a < b", "array_eq(a,b)"):
            assert cycle(peer, [parse(f"SELECT {expression} {source}"), bind(), execute]) == [
                (b"E", "42P22")
            ]
        source = '''FROM (SELECT ARRAY[NULL::text] COLLATE "POSIX" AS a,
                                 ARRAY['x'::text] COLLATE "C" AS b) AS s'''
        assert peer.query(f"SELECT a > b, array_gt(a,b), ROW(0,a) > ROW(0,b) {source}") == [
            ["t", "t", "t"]
        ]


def verify_routine_definitions(peers):
    examples = (
        (
            '"Def Probe"(a int DEFAULT 1) RETURNS int LANGUAGE sql STABLE STRICT AS $$SELECT a + 1$$',
            '"Def Probe"(integer)',
            'CREATE OR REPLACE FUNCTION public."Def Probe"(a integer DEFAULT 1)\n'
            ' RETURNS integer\n LANGUAGE sql\n STABLE STRICT\n'
            'AS $function$SELECT a + 1$function$\n',
        ),
        (
            "definition_table(n int) RETURNS TABLE(x int, y text) LANGUAGE sql AS $$SELECT n, n::text$$",
            "definition_table(integer)",
            "CREATE OR REPLACE FUNCTION public.definition_table(n integer)\n"
            " RETURNS TABLE(x integer, y text)\n LANGUAGE sql\n"
            "AS $function$SELECT n, n::text$function$\n",
        ),
        (
            "definition_pl() RETURNS text LANGUAGE plpgsql AS $$BEGIN RETURN '$functionx'; END$$",
            "definition_pl()",
            "CREATE OR REPLACE FUNCTION public.definition_pl()\n"
            " RETURNS text\n LANGUAGE plpgsql\n"
            "AS $functionxx$BEGIN RETURN '$functionx'; END$functionxx$\n",
        ),
    )
    for peer in peers:
        for declaration, signature, expected in examples:
            peer.query("CREATE FUNCTION " + declaration)
            query = f"SELECT pg_get_functiondef('{signature}'::regprocedure)"
            [[definition]] = peer.query(query)
            assert definition == expected, (signature, definition)
            peer.query(definition)
            assert peer.query(query) == [[expected]]
        assert peer.query(
            "SELECT attname, attnum, atttypid FROM pg_catalog.pg_attribute "
            "WHERE attrelid = 'pg_catalog.pg_proc'::regclass "
            "AND attname IN ('protrftypes', 'probin', 'proconfig') ORDER BY attnum"
        ) == [["protrftypes", "25", "1028"], ["probin", "27", "25"], ["proconfig", "29", "1009"]]
        assert peer.query(
            "SELECT proname, protrftypes, probin, proconfig FROM pg_catalog.pg_proc "
            "WHERE oid IN ('lower(text)'::regprocedure, 'definition_pl()'::regprocedure) "
            "ORDER BY proname"
        ) == [["definition_pl", None, None, None], ["lower", None, None, None]]
        assert peer.query(
            "SELECT proname, pg_get_expr(proargdefaults, 0), pg_typeof(proargdefaults) "
            "FROM pg_catalog.pg_proc WHERE oid IN "
            "('definition_pl()'::regprocedure, '\"Def Probe\"(integer)'::regprocedure, "
            "'pg_catalog.jsonb_set(jsonb,text[],jsonb,boolean)'::regprocedure) ORDER BY proname"
        ) == [["Def Probe", "1", "pg_node_tree"], ["definition_pl", None, "pg_node_tree"],
              ["jsonb_set", "true", "pg_node_tree"]]
        peer.query("CREATE FUNCTION definition_defaults(a integer = 7, b text DEFAULT 'x') "
                   "RETURNS integer LANGUAGE sql AS 'SELECT a'")
        assert peer.query(
            "SELECT pg_get_expr(proargdefaults, 0, true) FROM pg_catalog.pg_proc "
            "WHERE oid = 'definition_defaults(integer,text)'::regprocedure"
        ) == [["7, 'x'::text"]]
        assert peer.query(
            "SELECT count(prosqlbody) FROM pg_catalog.pg_proc "
            "WHERE oid IN (1810,1811,1812,2631,1741,1481,1708,1710,2074,2325,1215,1216,1993)"
        ) == [["13"]]
        assert peer.query(
            "SELECT proname, prosqlbody IS NULL, pg_typeof(prosqlbody) FROM pg_catalog.pg_proc "
            "WHERE oid IN ('definition_pl()'::regprocedure, 'lower(text)'::regprocedure, "
            "'\"Def Probe\"(integer)'::regprocedure) ORDER BY proname"
        ) == [["Def Probe", "t", "pg_node_tree"], ["definition_pl", "t", "pg_node_tree"],
              ["lower", "t", "pg_node_tree"]]
        for oid in (1708, 1216):
            try:
                peer.query(
                    f"SELECT pg_get_expr(prosqlbody, 0) FROM pg_catalog.pg_proc WHERE oid = {oid}::oid"
                )
            except WireError as error:
                assert (error.sqlstate, error.fields.get("M")) == (
                    "22023", "input is a query, not an expression",
                )
            else:
                raise AssertionError(f"pg_get_expr accepted the query body of {oid}")
        assert peer.query("SELECT pg_get_functiondef('lower(text)'::regprocedure)") == [[
            "CREATE OR REPLACE FUNCTION pg_catalog.lower(text)\n"
            " RETURNS text\n LANGUAGE internal\n IMMUTABLE PARALLEL SAFE STRICT\n"
            "AS $function$lower$function$\n"
        ]]
        assert peer.query("SELECT pg_get_functiondef(2082::oid)") == [[
            "CREATE OR REPLACE FUNCTION pg_catalog.pg_operator_is_visible(oid)\n"
            " RETURNS boolean\n LANGUAGE internal\n STABLE PARALLEL SAFE STRICT COST 10\n"
            "AS $function$pg_operator_is_visible$function$\n"
        ]]
        for oid, signature, result_type, expression in (
            (1810, "bit_length(bytea)", "integer", "(octet_length($1) * 8)"),
            (1811, "bit_length(text)", "integer", "(octet_length($1) * 8)"),
            (1812, "bit_length(bit)", "integer", "length($1)"),
            (2631, "int8pl_inet(bigint, inet)", "inet", "($2 + $1)"),
        ):
            assert peer.query(f"SELECT pg_get_functiondef({oid}::oid)") == [[
                f"CREATE OR REPLACE FUNCTION pg_catalog.{signature}\n"
                f" RETURNS {result_type}\n LANGUAGE sql\n"
                f" IMMUTABLE PARALLEL SAFE STRICT COST 1\nRETURN {expression}\n"
            ]]
        assert peer.query("SELECT pg_get_functiondef(4294967294::oid), pg_get_functiondef(NULL)") == [
            [None, None]
        ]
        try:
            peer.query("SELECT pg_get_functiondef('sum(integer)'::regprocedure)")
        except WireError as error:
            assert error.sqlstate == "42809", error
        else:
            raise AssertionError("pg_get_functiondef accepted an aggregate")

    for oid in (1741, 1481, 1708, 1710, 2074, 2325, 1215, 1216, 1993):
        query = f"SELECT procost, pg_get_functiondef(oid) FROM pg_catalog.pg_proc WHERE oid = {oid}::oid"
        expected = peers[0].query(query)
        [[_, definition]] = expected
        assert definition.startswith("CREATE OR REPLACE FUNCTION pg_catalog."), (oid, expected)
        for peer in peers[1:]:
            actual = peer.query(query)
            assert actual == expected, (oid, expected, actual)

    shadowed_bodies = (
        (1810, "pg_catalog.octet_length"),
        (1708, "pg_catalog.round"),
        (1710, "pg_catalog.trunc"),
        (2074, 'pg_catalog."substring"'),
        (1215, "FROM pg_catalog.pg_class"),
        (1216, "'pg_catalog.pg_class'::regclass"),
        (1993, "FROM pg_catalog.pg_shdescription"),
    )
    body_query = "SELECT prosqlbody FROM pg_catalog.pg_proc WHERE oid IN (1708, 1216) ORDER BY oid"
    original_bodies = [peer.query(body_query) for peer in peers]
    try:
        for peer in peers:
            peer.query("BEGIN")
            peer.query("CREATE FUNCTION public.round(numeric, integer) RETURNS numeric "
                       "LANGUAGE sql AS 'SELECT $1'")
            peer.query("CREATE FUNCTION public.trunc(numeric, integer, integer DEFAULT 1) "
                       "RETURNS numeric LANGUAGE sql AS 'SELECT $1'")
            peer.query("CREATE FUNCTION public.log(numeric, integer) RETURNS numeric "
                       "LANGUAGE sql AS 'SELECT $1'")
            peer.query("CREATE FUNCTION public.octet_length(bytea) RETURNS integer "
                       "LANGUAGE sql AS 'SELECT 1'")
            peer.query('CREATE FUNCTION public."substring"(text, text) RETURNS text '
                       "LANGUAGE sql AS 'SELECT $1'")
            peer.query("SET LOCAL search_path = public, pg_catalog")
            for name in ("pg_description", "pg_shdescription", "pg_class"):
                peer.query(f"CREATE TABLE {name} (payload integer)")
        for oid, qualified_reference in shadowed_bodies:
            query = f"SELECT pg_get_functiondef({oid}::oid)"
            [[expected]] = peers[0].query(query)
            assert qualified_reference in expected, (oid, expected)
            for peer in peers[1:]:
                actual = peer.query(query)
                assert actual == [[expected]], (oid, expected, actual)
        for peer, original in zip(peers, original_bodies):
            [[definition]] = peer.query("SELECT pg_get_functiondef(1741::oid)")
            assert definition.endswith("RETURN log((10)::numeric, $1)\n"), definition
            assert peer.query(body_query) == original
    finally:
        for peer in peers:
            peer.query("ROLLBACK")


def verify_routine_rename(peers):
    for peer in peers:
        peer.query("CREATE FUNCTION wire_rename_root(x int) RETURNS int RETURN x + 1")
        peer.query("CREATE FUNCTION wire_rename_root(text) RETURNS int RETURN 71")
        peer.query("CREATE FUNCTION wire_rename_inline(int) RETURNS int RETURN wire_rename_root($1)")
        peer.query("CREATE VIEW wire_rename_view AS SELECT wire_rename_root(3) AS n")
        peer.query("CREATE TABLE wire_rename_default (n int DEFAULT wire_rename_root(9))")
        peer.query("COMMENT ON FUNCTION wire_rename_root(int) IS 'same routine'")
        old_signature = "'wire_rename_root(int)'"
        new_signature = """'"Renamed Routine"(int)'"""
        rename = 'ALTER ROUTINE public.wire_rename_root(int) RENAME TO "Renamed Routine"'
        try:
            oid = peer.query(f"SELECT {old_signature}::regprocedure::oid")[0][0]
            peer.query("BEGIN")
            peer.query(rename)
            assert peer.query(f"SELECT to_regprocedure({old_signature}), {new_signature}::regprocedure::oid") == [
                [None, oid]
            ]
            assert peer.query("SELECT wire_rename_inline(4), n FROM wire_rename_view") == [["5", "4"]]
            assert peer.query("INSERT INTO wire_rename_default DEFAULT VALUES RETURNING n") == [["10"]]
            peer.query("ROLLBACK")
            assert peer.query(f"SELECT {old_signature}::regprocedure::oid, to_regprocedure({new_signature})") == [
                [oid, None]
            ]
            execute = frame(b"E", bytes(5))
            assert cycle(peer, [parse(rename), bind(), execute]) == []
            assert peer.query(
                f"SELECT {new_signature}::regprocedure::oid, "
                f"obj_description({new_signature}::regprocedure, 'pg_proc'), wire_rename_root('x'::text)"
            ) == [[oid, "same routine", "71"]]
            assert peer.query("SELECT wire_rename_inline(4), n FROM wire_rename_view") == [["5", "4"]]
            assert peer.query("INSERT INTO wire_rename_default DEFAULT VALUES RETURNING n") == [["10"]]
            assert '"Renamed Routine"' in peer.query(
                "SELECT pg_get_functiondef('wire_rename_inline(int)'::regprocedure)"
            )[0][0]
            assert '"Renamed Routine"' in peer.query("SELECT pg_get_viewdef('wire_rename_view'::regclass)")[0][0]
            assert '"Renamed Routine"' in peer.query(
                "SELECT pg_get_expr(adbin,adrelid) FROM pg_attrdef "
                "WHERE adrelid='wire_rename_default'::regclass"
            )[0][0]
            peer.query("CREATE FUNCTION wire_rename_root(int) RETURNS int RETURN 82")
            duplicate = 'ALTER FUNCTION "Renamed Routine"(int) RENAME TO wire_rename_root'
            assert cycle(peer, [parse(duplicate), bind(), execute]) == [(b"E", "42723")]
            assert peer.query('SELECT wire_rename_root(4), "Renamed Routine"(4)') == [["82", "5"]]
            assert peer.query("SELECT wire_rename_inline(4), n FROM wire_rename_view") == [["5", "4"]]
            assert peer.query("INSERT INTO wire_rename_default DEFAULT VALUES RETURNING n") == [["10"]]
        finally:
            if peer.ready_status != b"I":
                peer.query("ROLLBACK")
            peer.query("DROP VIEW wire_rename_view")
            peer.query("DROP TABLE wire_rename_default")
            peer.query("DROP FUNCTION wire_rename_inline(int)")
            peer.query('DROP FUNCTION IF EXISTS wire_rename_root(int), wire_rename_root(text), "Renamed Routine"(int)')


def verify_routine_schema_change(peers):
    original = "public.wire_move_routine(integer)"
    moved = "pg_catalog.wire_move_routine(integer)"
    move = f"ALTER FUNCTION {original} SET SCHEMA pg_catalog"
    move_back = f"ALTER ROUTINE {moved} SET SCHEMA public"
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query(f"CREATE FUNCTION {original} RETURNS integer RETURN $1 + 1")
        peer.query("CREATE FUNCTION public.wire_move_routine(text) RETURNS integer RETURN 71")
        peer.query("CREATE VIEW wire_moved_routine_view AS SELECT public.wire_move_routine(41) AS result")
        try:
            oid = peer.query(f"SELECT '{original}'::regprocedure::oid")[0][0]
            peer.query("BEGIN")
            peer.query("SAVEPOINT before_move")
            assert cycle(peer, [parse(move), bind(), execute]) == []
            assert peer.query(f"SELECT to_regprocedure('{original}'), '{moved}'::regprocedure::oid") == [[None, oid]]
            peer.query("ROLLBACK TO before_move")
            assert peer.query(f"SELECT '{original}'::regprocedure::oid, to_regprocedure('{moved}')") == [[oid, None]]
            peer.query("COMMIT")
            assert cycle(peer, [parse(move), bind(), execute]) == []
            assert peer.query(
                "SELECT n.nspname, p.oid FROM pg_catalog.pg_proc p "
                f"JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace WHERE p.oid = {oid}"
            ) == [["pg_catalog", oid]]
            assert peer.query(
                "SELECT wire_move_routine(41), pg_catalog.wire_move_routine(41), "
                "public.wire_move_routine('x'::text), result FROM wire_moved_routine_view"
            ) == [["42", "42", "71", "42"]]
            assert "pg_catalog.wire_move_routine" in peer.query(
                f"SELECT pg_get_functiondef('{moved}'::regprocedure)"
            )[0][0]
            assert cycle(peer, [parse(move_back), bind(), execute]) == []
            assert peer.query(f"SELECT '{original}'::regprocedure::oid") == [[oid]]
            for schema, sqlstate in (("public", None), ("missing_routine_schema", "3F000"), ("pg_toast", "0A000")):
                alter = f"ALTER FUNCTION {original} SET SCHEMA {schema}"
                assert cycle(peer, [parse(alter), bind(), execute]) == ([(b"E", sqlstate)] if sqlstate else [])
            assert cycle(peer, [parse(move), bind(), execute]) == []
            peer.query(f"CREATE FUNCTION {original} RETURNS integer RETURN 99")
            assert cycle(peer, [parse(move), bind(), execute]) == [(b"E", "42723")]
        finally:
            if peer.ready_status != b"I":
                peer.query("ROLLBACK")
            peer.query("DROP VIEW wire_moved_routine_view")
            peer.query(f"DROP FUNCTION IF EXISTS {original}, {moved}, public.wire_move_routine(text)")


def verify_moved_routine_overloads(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE FUNCTION public.length(integer) RETURNS integer RETURN $1 + 70")
        peer.query("CREATE FUNCTION public.sum(text) RETURNS integer RETURN 72")
        peer.query("CREATE FUNCTION public.text(integer) RETURNS text RETURN 'stored text overload'")
        try:
            peer.query("ALTER FUNCTION public.length(integer) SET SCHEMA pg_catalog")
            peer.query("ALTER FUNCTION public.sum(text) SET SCHEMA pg_catalog")
            peer.query("ALTER FUNCTION public.text(integer) SET SCHEMA pg_catalog")
            assert peer.query(
                "SELECT pg_catalog.length(1), pg_catalog.length('x'::text), "
                "pg_catalog.sum('x'::text), pg_catalog.sum(1), pg_catalog.text(5)"
            ) == [["71", "1", "72", "1", "stored text overload"]]
            peer.query("CREATE FUNCTION public.length(text) RETURNS integer RETURN 73")
            collision = "ALTER FUNCTION public.length(text) SET SCHEMA pg_catalog"
            assert cycle(peer, [parse(collision), bind(), execute]) == [(b"E", "42723")]
        finally:
            if peer.ready_status != b"I":
                peer.query("ROLLBACK")
            peer.query(
                "DROP FUNCTION IF EXISTS public.length(integer), pg_catalog.length(integer), "
                "public.sum(text), pg_catalog.sum(text), public.length(text), "
                "public.text(integer), pg_catalog.text(integer)"
            )


def verify_routine_creation_schema(peers):
    qualified = "pg_catalog.wire_catalog_create(integer)"
    unqualified = "wire_path_create(integer)"
    execute = frame(b"E", bytes(5))
    for peer in peers:
        try:
            create = f"CREATE FUNCTION {qualified} RETURNS integer RETURN $1 + 1"
            assert cycle(peer, [parse(create), bind(), execute]) == []
            oid = peer.query(f"SELECT '{qualified}'::regprocedure::oid")[0][0]
            peer.query(f"CREATE OR REPLACE FUNCTION {qualified} RETURNS integer RETURN $1 + 2")
            assert peer.query(f"SELECT '{qualified}'::regprocedure::oid, pg_catalog.wire_catalog_create(40)") == [
                [oid, "42"]
            ]
            peer.query("BEGIN")
            peer.query("SET LOCAL search_path = pg_catalog, public")
            peer.query(f"CREATE FUNCTION {unqualified} RETURNS integer RETURN $1 + 3")
            assert peer.query("SELECT pg_catalog.wire_path_create(39)") == [["42"]]
            peer.query("COMMIT")
            for name, state in (("pg_catalog.abs", "42723"), ("wire_missing_schema.abs", "3F000")):
                create = f"CREATE FUNCTION {name}(integer) RETURNS integer RETURN $1"
                outcome = cycle(peer, [parse(create), bind(), execute])
                assert outcome == [(b"E", state)], (create, outcome)
            assert peer.query("SELECT pg_catalog.abs(-7)") == [["7"]]
        finally:
            if peer.ready_status != b"I":
                peer.query("ROLLBACK")
            peer.query(f"DROP FUNCTION IF EXISTS {qualified}, pg_catalog.{unqualified}")


def verify_alter_routine_cross_session(port):
    with contextlib.closing(RawConnection(port)) as reader, contextlib.closing(RawConnection(port)) as writer:
        writer.query("CREATE TABLE wire_alter_target (n int)")
        writer.query(
            "CREATE FUNCTION wire_alter_writer(x int) RETURNS int BEGIN ATOMIC "
            "INSERT INTO wire_alter_target VALUES (x) RETURNING n; END"
        )
        try:
            statement = b"alter_routine_writer"
            assert cycle(reader, [parse("SELECT wire_alter_writer($1)", name=statement)]) == []

            def invoke(value):
                return cycle(reader, [bind((struct.pack("!i", value),), (1,), (1,), statement),
                                      frame(b"E", bytes(5))], with_message=True)

            writer.query("BEGIN")
            writer.query("ALTER FUNCTION wire_alter_writer(int) STABLE")
            assert invoke(1) == [(b"D", struct.pack("!Hii", 1, 4, 1))]
            writer.query("COMMIT")
            assert invoke(2) == [(b"E", "0A000", "INSERT is not allowed in a non-volatile function")]
            assert writer.query("SELECT n FROM wire_alter_target") == [["1"]]
            writer.query("ALTER ROUTINE wire_alter_writer(int) VOLATILE")
            assert invoke(3) == [(b"D", struct.pack("!Hii", 1, 4, 3))]
            assert writer.query("SELECT n FROM wire_alter_target ORDER BY n") == [["1"], ["3"]]
        finally:
            if writer.ready_status != b"I":
                writer.query("ROLLBACK")
            writer.query("DROP FUNCTION wire_alter_writer(int)")
            writer.query("DROP TABLE wire_alter_target")


def verify_bound_native_lengths(peers):
    for peer in peers:
        peer.query(
            "CREATE FUNCTION public.length(x bytea) RETURNS int LANGUAGE plpgsql "
            "IMMUTABLE AS $$BEGIN RETURN 42; END$$"
        )
        try:
            peer.query("SET search_path TO public, pg_catalog")
            assert peer.query(
                "SELECT length('\\x0001ff'::bytea), "
                "pg_catalog.length('\\x0001ff'::bytea), "
                "octet_length('\\x0001ff'::bytea), "
                "length('é'::text), octet_length('é'::text), "
                "pg_catalog.length(NULL::bytea), octet_length(NULL::text), length(B'01001')"
            ) == [["42", "3", "3", "1", "2", None, None, "5"]]
        finally:
            peer.query("RESET search_path")
            peer.query("DROP FUNCTION public.length(bytea)")


def verify_scalar_routine_costs(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_scalar_cost_input(n int)")
        peer.query("INSERT INTO wire_scalar_cost_input VALUES (1),(2),(3),(4),(5),(6),(7),(8),(9),(10)")
        peer.query("ANALYZE wire_scalar_cost_input")
        # PL/pgSQL keeps both calls visible to the C planner.
        peer.query(
            "CREATE FUNCTION wire_scalar_cost(x int) RETURNS int LANGUAGE plpgsql "
            "VOLATILE COST 120 AS $$BEGIN RETURN x + 1; END$$"
        )
        peer.query(
            "CREATE FUNCTION wire_scalar_qual(x int) RETURNS boolean LANGUAGE plpgsql "
            "VOLATILE COST 200 AS $$BEGIN RETURN x > 0; END$$"
        )
        peer.query(
            "CREATE FUNCTION wire_scalar_set(x int) RETURNS SETOF int "
            "LANGUAGE SQL VOLATILE COST 200 ROWS 2 AS 'SELECT x'"
        )
        nested = "SELECT wire_scalar_cost(wire_scalar_cost(n)) FROM wire_scalar_cost_input"
        filtered = "FROM wire_scalar_cost_input WHERE wire_scalar_qual(n)"

        def verify_cost(query, expected):
            plan = peer.query("EXPLAIN (COSTS ON) " + query)
            assert any(expected in row[0] for row in plan), (query, expected, plan)

        try:
            verify_cost(nested, "cost=0.00..7.10 rows=10")
            verify_cost("SELECT n " + filtered, "cost=0.00..6.10 rows=3")
            verify_cost(
                "SELECT n FROM wire_scalar_cost_input WHERE NOT wire_scalar_qual(n)",
                "cost=0.00..6.10 rows=7",
            )
            verify_cost(
                "SELECT n FROM wire_scalar_cost_input WHERE wire_scalar_qual(n) OR wire_scalar_qual(0)",
                "cost=0.00..11.10 rows=6",
            )
            verify_cost("SELECT * FROM wire_scalar_set(wire_scalar_cost(1))", "cost=0.80..0.82 rows=2")
            verify_cost(
                "SELECT wire_scalar_set(wire_scalar_cost(n)) FROM wire_scalar_cost_input",
                "cost=0.00..9.25 rows=20",
            )
            peer.query("BEGIN")
            peer.query("ALTER FUNCTION wire_scalar_cost(int) COST 200")
            verify_cost(nested, "cost=0.00..11.10 rows=10")
            verify_cost("SELECT wire_scalar_cost(n) " + filtered, "cost=0.00..7.60 rows=3")
            peer.query("ROLLBACK")
            verify_cost(nested, "cost=0.00..7.10 rows=10")
        finally:
            peer.query("ROLLBACK")
            peer.query("DROP FUNCTION wire_scalar_cost(int)")
            peer.query("DROP FUNCTION wire_scalar_qual(int)")
            peer.query("DROP FUNCTION wire_scalar_set(int)")
            peer.query("DROP TABLE wire_scalar_cost_input")


def verify_routine_unused_scalar_arguments(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE SEQUENCE wire_unused_scalar_seq")
        for name, strict in (("wire_unused_scalar", ""), ("wire_unused_strict", "STRICT")):
            peer.query(
                f"CREATE FUNCTION {name}(v int, ignored bigint) RETURNS int "
                f"LANGUAGE SQL VOLATILE {strict} AS 'SELECT $1'"
            )
        try:
            for step in (1, 4):
                unused = "wire_unused_scalar(10,nextval('wire_unused_scalar_seq'))"
                strict = "wire_unused_strict(10,nextval('wire_unused_scalar_seq'))"
                assert peer.query(f"SELECT {unused}") == [["10"]]
                assert cycle(peer, [parse(f"SELECT {unused}"), bind(results=(1,)), execute]) == [
                    (b"D", struct.pack("!Hii", 1, 4, 10)),
                ]
                assert peer.query("SELECT nextval('wire_unused_scalar_seq')") == [[str(step)]]
                assert peer.query(f"SELECT {strict}") == [["10"]]
                assert cycle(peer, [parse(f"SELECT {strict}"), bind(results=(1,)), execute]) == [
                    (b"D", struct.pack("!Hii", 1, 4, 10)),
                ]
        finally:
            peer.query("DROP FUNCTION wire_unused_scalar(int,bigint), wire_unused_strict(int,bigint)")
            peer.query("DROP SEQUENCE wire_unused_scalar_seq")


def verify_portal_unary_integer_routine(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE SEQUENCE wire_unary_seq")
        peer.query(
            "CREATE FUNCTION wire_unary(n bigint) RETURNS bigint "
            "LANGUAGE SQL IMMUTABLE STRICT AS 'SELECT n + 1'"
        )
        try:
            assert cycle(peer, [parse("SELECT wire_unary(nextval('wire_unary_seq'))"),
                                bind(results=(1,)), execute]) == [
                (b"D", struct.pack("!Hiq", 1, 8, 2)),
            ]
            assert peer.query("SELECT nextval('wire_unary_seq')") == [["2"]]
            assert cycle(peer, [parse("SELECT wire_unary($1)", (20,))]) == []
            for value, expected in (
                (None, [(b"D", struct.pack("!Hi", 1, -1))]),
                (struct.pack("!q", 2**63 - 1), [(b"E", "22003")]),
                (struct.pack("!q", -(2**63)), [(b"D", struct.pack("!Hiq", 1, 8, -(2**63) + 1))]),
            ):
                assert cycle(peer, [bind((value,), (1,), (1,)), execute]) == expected
        finally:
            peer.query("DROP FUNCTION wire_unary(bigint)")
            peer.query("DROP SEQUENCE wire_unary_seq")


def verify_scalar_routine_catalog_boundary(port):
    with contextlib.closing(RawConnection(port)) as reader, contextlib.closing(RawConnection(port)) as writer:
        writer.query("CREATE TABLE wire_scalar_refresh(k int)")
        writer.query("INSERT INTO wire_scalar_refresh VALUES (20)")
        writer.query("CREATE FUNCTION wire_pinned_scalar(v int DEFAULT 10) RETURNS int IMMUTABLE RETURN v")
        try:
            sql = "SELECT wire_pinned_scalar()"
            reader.query("BEGIN")
            assert reader.query(sql) == [["10"]]
            writer.query(
                "CREATE OR REPLACE FUNCTION wire_pinned_scalar(v int DEFAULT 30) RETURNS int IMMUTABLE RETURN -v"
            )
            assert reader.query(sql) == [["10"]]
            result = cycle(reader, [parse(sql), bind(results=(1,)), frame(b"E", bytes(5))], with_message=True)
            assert result == [(b"D", struct.pack("!Hii", 1, 4, 10))], result
            assert reader.query("SELECT wire_pinned_scalar(k) FROM wire_scalar_refresh") == [["-20"]]
            assert reader.query(sql) == [["-30"]]
            reader.query("ROLLBACK")
            assert reader.query(sql) == [["-30"]]
        finally:
            if reader.ready_status != b"I":
                reader.query("ROLLBACK")
            writer.query("DROP FUNCTION wire_pinned_scalar(int)")
            writer.query("DROP TABLE wire_scalar_refresh")


def verify_routine_identity_plans(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE TABLE wire_identity_left(k integer NOT NULL)")
        peer.query("CREATE TABLE wire_identity_right(k integer NOT NULL)")
        peer.query("CREATE FUNCTION wire_identity(v integer) RETURNS integer IMMUTABLE RETURN v")
        try:
            for table in ("wire_identity_left", "wire_identity_right"):
                peer.query(f"INSERT INTO {table} SELECT i FROM generate_series(1,320) AS s(i)")
                peer.query(f"ANALYZE {table}")
            join = ("SELECT count(*) FROM wire_identity_left l JOIN wire_identity_right r "
                    "ON wire_identity(l.k)=r.k")
            assert any("Hash" in line and "Join" in line for [line] in peer.query("EXPLAIN " + join))
            assert peer.query(join) == [["320"]]
            assert cycle(peer, [parse(join), bind(results=[1]), execute]) == [
                (b"D", struct.pack("!Hiq", 1, 8, 320)),
            ]
            peer.query("CREATE INDEX wire_identity_order_idx ON wire_identity_left(k)")
            ordered = "SELECT k FROM wire_identity_left ORDER BY wire_identity(k) LIMIT 3"
            assert any("wire_identity_order_idx" in line for [line] in peer.query("EXPLAIN " + ordered))
            assert peer.query(ordered) == [["1"], ["2"], ["3"]]
            peer.query("CREATE OR REPLACE FUNCTION wire_identity(v integer) RETURNS integer IMMUTABLE RETURN -v")
            assert peer.query(join) == [["0"]]
            assert peer.query(ordered) == [["320"], ["319"], ["318"]]
        finally:
            peer.query("DROP FUNCTION wire_identity(integer)")
            peer.query("DROP TABLE wire_identity_left,wire_identity_right")


def verify_routine_join_filter_cost(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_cost_left(n int)")
        peer.query("CREATE TABLE wire_cost_right(n int)")
        peer.query("INSERT INTO wire_cost_left VALUES (1), (2), (3), (4)")
        peer.query("INSERT INTO wire_cost_right VALUES (1), (2), (3), (4), (5)")
        peer.query("ANALYZE wire_cost_left")
        peer.query("ANALYZE wire_cost_right")
        peer.query(
            "CREATE FUNCTION wire_join_guard(x int, y int) RETURNS boolean LANGUAGE plpgsql "
            "VOLATILE COST 120 AS $$BEGIN RETURN x < y; END$$"
        )
        query = "SELECT l.n, r.n FROM wire_cost_left l JOIN wire_cost_right r ON wire_join_guard(l.n, r.n)"

        def explain_total(query, rows, node=None):
            plan = peer.query("EXPLAIN (COSTS ON) " + query)
            estimate = re.search(r"cost=[0-9.]+\.\.([0-9.]+) rows=(\d+)", plan[0][0])
            assert estimate and int(estimate[2]) == rows, plan
            if node:
                assert any(node in row[0] for row in plan), plan
            return Decimal(estimate[1])

        try:
            low = explain_total(query, 7)
            peer.query("ALTER FUNCTION wire_join_guard(int, int) COST 200")
            assert explain_total(query, 7) - low == Decimal("4.00")
            assert sorted(peer.query(query)) == [
                [str(x), str(y)] for x in range(1, 5) for y in range(x + 1, 6)
            ]
            peer.query("INSERT INTO wire_cost_left VALUES (6)")
            peer.query("ANALYZE wire_cost_left")
            peer.query("ALTER FUNCTION wire_join_guard(int, int) COST 120")
            left_join = query.replace(" JOIN ", " LEFT JOIN ")
            low = explain_total(left_join, 8, "Nested Loop")
            peer.query("ALTER FUNCTION wire_join_guard(int, int) COST 200")
            assert explain_total(left_join, 8, "Nested Loop") - low == Decimal("5.00")
            assert sorted(peer.query(left_join)) == [
                [str(x), str(y)] for x in range(1, 5) for y in range(x + 1, 6)
            ] + [["6", None]]
        finally:
            peer.query("DROP FUNCTION wire_join_guard(int, int)")
            peer.query("DROP TABLE wire_cost_left")
            peer.query("DROP TABLE wire_cost_right")


def verify_routine_cost_scan_choice(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_cost_path(n int, m int NOT NULL)")
        peer.query("INSERT INTO wire_cost_path SELECT i, i FROM generate_series(1, 2000) AS g(i)")
        peer.query("CREATE INDEX wire_cost_path_n ON wire_cost_path(n)")
        peer.query("CREATE INDEX wire_cost_path_m ON wire_cost_path(m)")
        peer.query("ANALYZE wire_cost_path")
        peer.query(
            "CREATE FUNCTION wire_cost_guard(x int) RETURNS boolean LANGUAGE plpgsql "
            "VOLATILE COST 1 AS $$BEGIN RETURN x > 0; END$$"
        )
        # Fetch m from the heap and match enough rows that both planners prefer
        # a sequential scan until the cost of evaluating the guard increases.
        where = "FROM wire_cost_path WHERE n < 1700 AND wire_cost_guard(n)"
        explain = "EXPLAIN (COSTS OFF) SELECT n, m " + where
        ordered = "SELECT n " + where + " ORDER BY m DESC"
        try:
            plan = peer.query(explain)
            assert any("Seq Scan on wire_cost_path" in row[0] for row in plan), plan
            peer.query("ALTER FUNCTION wire_cost_guard(int) COST 200")
            plan = peer.query(explain)
            assert any("Index Scan using wire_cost_path_n" in row[0] for row in plan), plan
            assert peer.query("SELECT count(*) " + where) == [["1699"]]
            plan = peer.query("EXPLAIN (COSTS OFF) " + ordered)
            assert any("Index Scan using wire_cost_path_n" in row[0] for row in plan), plan
            assert any(row[0].startswith("Sort") for row in plan), plan
            assert peer.query(ordered) == [[str(n)] for n in range(1699, 0, -1)]
        finally:
            peer.query("DROP FUNCTION wire_cost_guard(int)")
            peer.query("DROP TABLE wire_cost_path")


def verify_routine_planner_estimates(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query(
            "CREATE FUNCTION wire_estimated_set() RETURNS SETOF int "
            "LANGUAGE SQL VOLATILE COST 120.5 ROWS 8 AS 'SELECT 1'"
        )
        try:
            metadata = (
                "SELECT procost, prorows FROM pg_proc WHERE oid='wire_estimated_set()'::regprocedure"
            )
            explain = "EXPLAIN (COSTS ON) SELECT * FROM wire_estimated_set()"
            assert peer.query(metadata) == [["120.5", "8"]]
            plan = peer.query(explain)
            assert any("cost=0.30..0.38 rows=8" in row[0] for row in plan), plan
            peer.query("BEGIN")
            peer.query("ALTER FUNCTION wire_estimated_set() COST 200 ROWS 16")
            assert peer.query(metadata) == [["200", "16"]]
            plan = peer.query(explain)
            assert any("cost=0.50..0.66 rows=16" in row[0] for row in plan), plan
            peer.query("ROLLBACK")
            assert peer.query(metadata) == [["120.5", "8"]]
            assert cycle(peer, [parse("ALTER ROUTINE wire_estimated_set() COST 200 ROWS 7"),
                                bind(), execute]) == []
            definition = peer.query("SELECT pg_get_functiondef('wire_estimated_set()'::regprocedure)")[0][0]
            assert "COST 200" in definition and "ROWS 7" in definition, definition
            peer.query(definition)
            assert peer.query(metadata) == [["200", "7"]]
            assert peer.query("SELECT * FROM wire_estimated_set()") == [["1"]]
            for command, message in (
                ("ALTER FUNCTION wire_estimated_set() COST -1", "COST must be positive"),
                ("ALTER FUNCTION wire_estimated_set() ROWS 0", "ROWS must be positive"),
                ("ALTER FUNCTION wire_estimated_set() COST 1e-50", "COST must be positive"),
                ("ALTER FUNCTION wire_estimated_set() ROWS 1e-50", "ROWS must be positive"),
                ("CREATE FUNCTION wire_scalar_rows() RETURNS int ROWS 2 RETURN 1",
                 "ROWS is not applicable when function does not return a set"),
            ):
                assert cycle(peer, [parse(command), bind(), execute], with_message=True) == [
                    (b"E", "22023", message)
                ]
            peer.query("ALTER FUNCTION wire_estimated_set() COST 1e39 ROWS 1e400")
            assert peer.query(metadata) == [["Infinity", "Infinity"]]
            assert peer.query(explain)
        finally:
            if peer.ready_status != b"I":
                peer.query("ROLLBACK")
            peer.query("DROP FUNCTION IF EXISTS wire_estimated_set(), wire_scalar_rows()")


def verify_array_search(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT array_position(NULL,NULL), array_position('{}',NULL), "
            "array_position(ARRAY[1],1::bigint), array_position(ARRAY[1],NULL,NULL), "
            "array_position(ARRAY[]::integer[],1,NULL), array_position(ARRAY[1],1,99)"
        ) == [[None, None, "1", None, None, None]]
        assert peer.query(
            "SELECT array_position('[-2:1]={1,NULL,1,NULL}'::int[],1), "
            "array_position('[-2:1]={1,NULL,1,NULL}'::int[],1,-1), "
            "array_positions('[-2:1]={1,NULL,1,NULL}'::int[],NULL), "
            "array_positions(ARRAY[1,2],3), array_positions(NULL,1)"
        ) == [["-2", "0", "{-1,1}", "{}", None]]
        assert peer.query(
            "SELECT array_position('1 2'::int2vector,2::bigint), "
            "array_position('1 2'::oidvector,2::oid), "
            "array_position(ARRAY['a'::name], 'a'::text), array_positions('{}',NULL)"
        ) == [["1", "1", "1", "{}"]]
        for expression, sqlstate in (
            ("array_position(ARRAY[1,NULL],NULL,NULL)", "22004"),
            ("array_positions(ARRAY[ARRAY[1]],1)", "0A000"),
            ("array_position(ARRAY[1], true)", "42883"),
            ("array_position(ARRAY[NULL::json],NULL::json)", "42883"),
            ("array_position(ARRAY['a'] COLLATE \"C\",'a' COLLATE \"POSIX\")", "42P21"),
        ):
            result = cycle(peer, [parse("SELECT " + expression), bind(), execute])
            assert result == [(b"E", sqlstate)], (expression, result)
        parameter_sql = "SELECT array_position(ARRAY[2,3],$1,$2)"
        result = cycle(peer, [parse(parameter_sql),
                              bind((struct.pack("!i", 3), struct.pack("!i", 1)), (1,), (1,)), execute])
        assert result == [(b"D", struct.pack("!Hii", 1, 4, 2))], result
        parameter_sql = "SELECT array_position($1,3)"
        result = cycle(peer, [parse(parameter_sql), bind((b"{2,3}",), results=(1,)), execute])
        assert result == [(b"D", struct.pack("!Hii", 1, 4, 2))], result
        parameter_sql = "SELECT array_positions('[-2:1]={1,NULL,1,NULL}'::int[],$1)"
        payload = struct.pack("!9i", 1, 0, 23, 2, 1, 4, -1, 4, 1)
        result = cycle(peer, [parse(parameter_sql), bind((None,), results=(1,)), execute])
        assert result == [(b"D", struct.pack("!Hi", 1, len(payload)) + payload)], result
        peer.query("CREATE FUNCTION public.array_position(int[],int) RETURNS int RETURN 88")
        try:
            assert peer.query(
                "SELECT array_position(ARRAY[1],1), pg_catalog.array_position(ARRAY[1],1), "
                "array_position(ARRAY[1],1::bigint)"
            ) == [["88", "1", "1"]]
        finally:
            peer.query("DROP FUNCTION public.array_position(int[],int)")


def verify_array_edit(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT array_remove('[-2:1]={1,NULL,2,NULL}'::int[],NULL), "
            "array_replace('[-2:1]={1,NULL,2,NULL}'::int[],NULL,9), "
            "array_remove(ARRAY[1,1],1), array_remove(NULL,1), "
            "array_replace(ARRAY[ARRAY[1,2],ARRAY[1,3]],1,NULL)"
        ) == [["[-2:-1]={1,2}", "[-2:1]={1,9,2,9}", "{}", None, "{{NULL,2},{NULL,3}}"]]
        assert peer.query(
            "SELECT pg_typeof(array_replace(ARRAY[1],1,2::bigint))::text, "
            "array_replace(ARRAY[1],1,2::bigint), "
            "array_remove('1 2 1'::int2vector,1::bigint), "
            "array_replace(ARRAY[]::json[],NULL,NULL)"
        ) == [["bigint[]", "{2}", "[0:0]={2}", "{}"]]
        for expression, sqlstate in (
            ("array_remove(ARRAY[ARRAY[1]],1)", "0A000"),
            ("array_replace(ARRAY[NULL::json],NULL,NULL)", "42883"),
            ("array_replace(ARRAY[1],1,true)", "42883"),
            ('array_replace(ARRAY[\'a\'] COLLATE "C",\'a\',\'b\' COLLATE "POSIX")', "42P21"),
        ):
            result = cycle(peer, [parse("SELECT " + expression), bind(), execute])
            assert result == [(b"E", sqlstate)], (expression, result)
        parameter_sql = "SELECT array_replace(ARRAY[1,2],$1,$2)"
        payload = struct.pack("!9i", 1, 0, 23, 2, 1, 4, 9, 4, 2)
        result = cycle(peer, [
            parse(parameter_sql), bind((struct.pack("!i", 1), struct.pack("!i", 9)), (1,), (1,)), execute,
        ])
        assert result == [(b"D", struct.pack("!Hi", 1, len(payload)) + payload)], result


def verify_stored_column_collations(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query(
            'CREATE TABLE wire_column_collation ('
            'x text[] COLLATE pg_catalog."C", y text DEFAULT \'a\' COLLATE "POSIX", '
            'z text DEFAULT (\'z\' COLLATE "POSIX"), numbers text COLLATE "C", '
            'different boolean DEFAULT true IS DISTINCT FROM false NOT NULL)'
        )
        try:
            peer.query("INSERT INTO wire_column_collation(x,numbers) VALUES (ARRAY['a'],'42')")
            alter = 'ALTER TABLE wire_column_collation ADD COLUMN extra text COLLATE "C" DEFAULT \'added\''
            assert cycle(peer, [parse(alter), bind(), execute]) == []
            assert peer.query(
                "SELECT COLLATION FOR (x), COLLATION FOR (y), COLLATION FOR (z), "
                "COLLATION FOR (extra), extra, different FROM wire_column_collation"
            ) == [['"C"', '"POSIX"', '"default"', '"C"', "added", "t"]]
            assert peer.query(
                "UPDATE wire_column_collation SET y=y "
                "RETURNING COLLATION FOR (x), COLLATION FOR (y)"
            ) == [['"C"', '"POSIX"']]
            result = cycle(peer, [
                parse("SELECT array_remove(x,y) FROM wire_column_collation"), bind(), execute,
            ])
            assert result == [(b"E", "42P22")], result
            peer.query("CREATE INDEX wire_column_collation_idx ON wire_column_collation(y)")
            assert peer.query(
                "SELECT indcollation::text FROM pg_index "
                "WHERE indexrelid='wire_column_collation_idx'::regclass"
            ) == [["951"]]
            peer.query("ALTER TABLE wire_column_collation ALTER COLUMN numbers TYPE int USING numbers::int")
            assert peer.query(
                "SELECT attcollation FROM pg_attribute WHERE attrelid='wire_column_collation'::regclass "
                "AND attname='numbers'"
            ) == [["0"]]
            assert peer.query("SELECT numbers FROM wire_column_collation") == [["42"]]
            for definition, sqlstate in (
                ('bad int COLLATE "C"', "42804"),
                ("bad text COLLATE wire_unknown_collation", "42704"),
                ('bad text COLLATE "C" COLLATE "POSIX"', "42601"),
            ):
                result = cycle(peer, [
                    parse(f"ALTER TABLE wire_column_collation ADD COLUMN {definition}"), bind(), execute,
                ])
                assert result == [(b"E", sqlstate)], (definition, result)
        finally:
            peer.query("DROP TABLE wire_column_collation")


def verify_routine_default_collation_replay(peers):
    for peer in peers:
        routine = "wire_default_collation"
        peer.query(
            f"CREATE FUNCTION {routine}(text) RETURNS text RETURN COLLATION FOR ($1)"
        )
        try:
            peer.query(
                'CREATE TABLE wire_defaults (x text DEFAULT wire_default_collation(\'a\' COLLATE "POSIX"), '
                'matches boolean DEFAULT wire_default_collation(\'a\') = (\'value\' COLLATE "C"), '
                'overridden text DEFAULT wire_default_collation(lower(\'A\' COLLATE "POSIX") COLLATE "C"))'
            )
            try:
                renamed = "wire_renamed_default_collation"
                peer.query(f"ALTER FUNCTION {routine}(text) RENAME TO {renamed}")
                routine = renamed
                [[argument_default], [comparison_default], [override_default]] = peer.query(
                    "SELECT pg_get_expr(adbin,adrelid) FROM pg_attrdef "
                    "WHERE adrelid = 'wire_defaults'::regclass ORDER BY adnum"
                )
                assert 'COLLATE' in argument_default and '"POSIX"' in argument_default, argument_default
                assert 'COLLATE' in comparison_default and '"C"' in comparison_default, comparison_default
                assert override_default.count("COLLATE") == 2, override_default
                assert all(routine in sql for sql in (argument_default, comparison_default, override_default))
                peer.query(
                    f"CREATE TABLE wire_default_copy (x text DEFAULT {argument_default}, "
                    f"matches boolean DEFAULT {comparison_default}, overridden text DEFAULT {override_default})"
                )
                try:
                    original, replay = (
                        peer.query(f"INSERT INTO {table} DEFAULT VALUES RETURNING x, matches, overridden")
                        for table in ("wire_defaults", "wire_default_copy")
                    )
                    assert replay == original, (original, replay)
                finally:
                    peer.query("DROP TABLE wire_default_copy")
            finally:
                peer.query("DROP TABLE wire_defaults")
        finally:
            peer.query(f"DROP FUNCTION {routine}(text)")


def verify_array_routine_collations(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query('CREATE VIEW wire_array_collation AS SELECT ARRAY[\'a\'] COLLATE "C" AS x, '
                   '\'a\' COLLATE "POSIX" AS y')
        peer.query('CREATE VIEW wire_array_null_collation AS SELECT ARRAY[NULL::text] COLLATE "C" AS x, '
                   'NULL::text COLLATE "POSIX" AS y')
        try:
            for expression in ("array_position(x,y)", "array_positions(x,y)",
                               "array_remove(x,y)", "array_replace(x,y,'b')"):
                result = cycle(peer, [parse(f"SELECT {expression} FROM wire_array_collation"), bind(), execute])
                assert result == [(b"E", "42P22")], (expression, result)
            assert peer.query(
                "SELECT array_replace(x,y,'b'), array_position(x,y), array_remove(x,y) "
                "FROM wire_array_null_collation"
            ) == [["{b}", "1", "{}"]]
            assert peer.query(
                'SELECT array_replace(x,y,\'b\' COLLATE "C"), '
                'COLLATION FOR (array_replace(x,y,\'b\' COLLATE "C")) FROM wire_array_collation'
            ) == [["{b}", '"C"']]
        finally:
            peer.query("DROP VIEW wire_array_collation, wire_array_null_collation")


def native_trigram_routine(name, arguments, result, volatility="i"):
    """Match pg_trgm's declarations with the native internal language and no shared library."""
    return dict(
        proname=name, proowner="10", prolang="12", procost="1", prorows="0", provariadic="0",
        prosupport="-", prokind="f", prosecdef="f", proleakproof="f", proisstrict="t", proretset="f",
        provolatile=volatility, proparallel="s", pronargs=str(len(arguments.split())), pronargdefaults="0",
        prorettype=result, proargtypes=arguments, proallargtypes=None, proargmodes=None, proargnames=None,
        protrftypes=None, prosrc=name, probin=None, proconfig=None,
    )


def verify_native_routine_catalog_inventory(peers):
    fields = (
        "proname", "proowner", "prolang", "procost", "prorows", "provariadic", "prosupport",
        "prokind", "prosecdef", "proleakproof", "proisstrict", "proretset", "provolatile",
        "proparallel", "pronargs", "pronargdefaults", "prorettype", "proargtypes", "proallargtypes",
        "proargmodes", "proargnames", "protrftypes", "prosrc", "probin", "proconfig",
    )
    query = f"SELECT oid,{','.join(fields)} FROM pg_proc WHERE pronamespace = 'pg_catalog'::regnamespace"
    # The reference C server is first. Compare every native routine admitted by Lisp.
    reference = {oid: values for oid, *values in peers[0].query(query)}
    plpgsql_signatures = {
        "15996": ("plpgsql_call_handler", ""),
        "15997": ("plpgsql_inline_handler", "2281"),
        "15998": ("plpgsql_validator", "26"),
    }
    native_partition_plans = {
        "15999": ("2205 20 20 23 20", "20,20,19,25,2205"),
        "16000": ("2205 1114 1186 23 1114", "1114,1114,19,25,2205"),
        "16001": ("2205 1184 1186 23 1184", "1184,1184,19,25,2205"),
    }
    native_maintenance_actions = {
        "16002": ("configure_partition_maintenance", "2205 20 20 23", "20", "{parent,origin,stride,horizon}", "4"),
        "16003": ("configure_partition_maintenance", "2205 1114 1186 23", "20", "{parent,origin,stride,horizon}", "4"),
        "16004": ("configure_partition_maintenance", "2205 1184 1186 23", "20", "{parent,origin,stride,horizon}", "4"),
        "16005": ("run_partition_maintenance", "2205 20 23", "23", "{parent,as_of,max_actions}", "3"),
        "16006": ("run_partition_maintenance", "2205 1114 23", "23", "{parent,as_of,max_actions}", "3"),
        "16007": ("run_partition_maintenance", "2205 1184 23", "23", "{parent,as_of,max_actions}", "3"),
        "16008": ("configure_partition_retention", "2205 23 25", "20", "{parent,keep_previous,action}", "3"),
        "16012": ("configure_partition_automation", "2205 16", "20", "{parent,enabled}", "2"),
    }
    native_retention_runs = {
        "16009": "2205 20 23",
        "16010": "2205 1114 23",
        "16011": "2205 1184 23",
    }
    # The bare C reference catalog has no pg_trgm routines.
    native_trigrams = {
        "16014": native_trigram_routine("similarity", "25 25", "700"),
        "16015": native_trigram_routine("similarity_op", "25 25", "16", volatility="s"),
        "16022": native_trigram_routine("gin_extract_value_trgm", "25 2281", "2281"),
        "16023": native_trigram_routine("gin_extract_query_trgm", "25 2281 21 2281 2281 2281 2281", "2281"),
        "16024": native_trigram_routine("gin_trgm_consistent", "2281 21 25 23 2281 2281 2281 2281", "16"),
        "16025": native_trigram_routine("gin_trgm_triconsistent", "2281 21 25 23 2281 2281 2281", "18"),
    }
    proargtypes = fields.index("proargtypes")
    probin = fields.index("probin")
    reference_by_signature = {(values[0], values[proargtypes]): values for values in reference.values()}
    for peer in peers[1:]:
        rows = peer.query(query)
        assert rows, "pg_catalog.pg_proc did not expose any routines"
        seen_native_plans = set()
        seen_native_actions = set()
        seen_retention = set()
        seen_trigrams = set()
        seen_status = False
        for oid, *values in rows:
            expected = reference.get(oid)
            if oid in native_trigrams:
                assert oid not in seen_trigrams, ("duplicate trigram routine", oid)
                seen_trigrams.add(oid)
                expected = [native_trigrams[oid][field] for field in fields]
            if oid == "16013":
                seen_status = True
                outputs = (
                    ("parent_oid", "26"), ("policy_revision", "20"),
                    ("descriptor_generation", "20"), ("key_type", "25"),
                    ("origin", "25"), ("stride_kind", "25"), ("stride", "25"),
                    ("horizon", "23"), ("retention_count", "23"),
                    ("retention_action", "25"), ("automatic", "16"),
                    ("enabled", "16"), ("next_action", "25"),
                    ("next_lower", "25"), ("next_upper", "25"),
                    ("last_success_at", "1184"), ("last_error", "25"),
                    ("retry_count", "23"), ("next_retry_at", "1184"),
                    ("work_performed", "20"), ("pending_analyze", "23"),
                    ("queue_status", "25"), ("last_completed_phase", "25"),
                    ("failed_action", "25"), ("failed_lower", "25"),
                    ("failed_upper", "25"),
                )
                for field, wanted in (
                    ("proname", "partition_maintenance_status"),
                    ("proargtypes", "2205"), ("prorettype", "2249"),
                    ("prolang", "12"), ("proretset", "t"),
                    ("provolatile", "v"), ("proisstrict", "t"),
                    ("pronargs", "1"), ("prorows", "1"),
                    ("proallargtypes", "{2205," + ",".join(kind for _, kind in outputs) + "}"),
                    ("proargmodes", "{" + ",".join(("i",) + ("o",) * len(outputs)) + "}"),
                    ("proargnames", "{parent," + ",".join(name for name, _ in outputs) + "}"),
                    ("prosrc", "partition_maintenance_status"),
                ):
                    assert values[fields.index(field)] == wanted, (oid, field, values)
                continue
            if oid in native_retention_runs:
                seen_retention.add(oid)
                inputs = native_retention_runs[oid]
                for field, wanted in (
                    ("proname", "run_partition_retention"), ("proargtypes", inputs),
                    ("prorettype", "2249"), ("prolang", "12"),
                    ("proretset", "t"), ("provolatile", "v"),
                    ("proisstrict", "t"), ("pronargs", "3"), ("prorows", "129"),
                    ("proallargtypes", "{" + inputs.replace(" ", ",") + ",26,25,25}"),
                    ("proargmodes", "{i,i,i,o,o,o}"),
                    ("proargnames", "{parent,as_of,max_actions,child_oid,bound,action}"),
                    ("prosrc", "run_partition_retention"),
                ):
                    assert values[fields.index(field)] == wanted, (oid, field, values)
                continue
            if oid in native_maintenance_actions:
                seen_native_actions.add(oid)
                name, inputs, result, argnames, nargs = native_maintenance_actions[oid]
                for field, wanted in (
                    ("proname", name), ("proargtypes", inputs), ("prorettype", result),
                    ("prolang", "12"), ("proretset", "f"),
                    ("provolatile", "v"), ("proisstrict", "t"),
                    ("proargnames", argnames), ("pronargs", nargs),
                    ("proallargtypes", None), ("proargmodes", None),
                    ("prosrc", name),
                ):
                    assert values[fields.index(field)] == wanted, (oid, field, values)
                continue
            if oid in native_partition_plans:
                seen_native_plans.add(oid)
                # This planner is native to pg-lisp; C has no matching policy API.
                assert values[0] == "plan_partition_maintenance", (oid, values)
                inputs, outputs = native_partition_plans[oid]
                assert values[proargtypes] == inputs, (oid, values)
                assert values[fields.index("proallargtypes")] == (
                    "{" + inputs.replace(" ", ",") + "," + outputs + "}"
                ), (oid, values)
                assert values[fields.index("proargmodes")] == "{i,i,i,i,i,o,o,o,o,o}", (oid, values)
                assert values[fields.index("proargnames")] == (
                    "{parent,origin,stride,horizon,as_of,lower_bound,upper_bound,"
                    "partition_name,action,related_relation}"
                ), (oid, values)
                for field, wanted in (
                    ("prolang", "12"), ("prorettype", "2249"),
                    ("proretset", "t"), ("provolatile", "v"), ("proisstrict", "t"),
                ):
                    assert values[fields.index(field)] == wanted, (oid, field, values)
                continue
            if oid in plpgsql_signatures:
                # The Lisp runtime supplies these callbacks without a loadable module.
                signature = plpgsql_signatures[oid]
                assert (values[0], values[proargtypes]) == signature, (oid, values)
                expected = list(reference_by_signature[signature])
                assert expected[probin] == "$libdir/plpgsql", (signature, expected[probin])
                expected[probin] = None
            assert expected is not None, (oid, values[0])
            for column, actual, wanted in zip(fields, values, expected, strict=True):
                assert actual == wanted, (oid, values[0], column, actual, wanted)
        assert seen_native_plans == native_partition_plans.keys(), seen_native_plans
        assert seen_native_actions == native_maintenance_actions.keys(), seen_native_actions
        assert seen_retention == native_retention_runs.keys(), seen_retention
        assert seen_trigrams == native_trigrams.keys(), (
            "missing trigram routines", native_trigrams.keys() - seen_trigrams
        )
        assert seen_status, "native partition status OID 16013 is missing"


def verify_routine_parallel_metadata(peers):
    execute = frame(b"E", bytes(5))
    signature = "wire_parallel(int)"
    probe = (
        "SELECT oid, proparallel, pg_get_functiondef(oid) FROM pg_proc "
        f"WHERE oid='{signature}'::regprocedure"
    )
    for peer in peers:
        peer.query('CREATE FUNCTION wire_parallel(int) RETURNS int LANGUAGE SQL IMMUTABLE PARALLEL "safe" STRICT '
                   "AS 'SELECT $1'")
        try:
            oid, mode, definition = peer.query(probe)[0]
            assert mode == "s" and " IMMUTABLE PARALLEL SAFE STRICT\n" in definition
            peer.query("BEGIN")
            alteration = f"ALTER ROUTINE {signature} PARALLEL RESTRICTED"
            assert cycle(peer, [parse(alteration), bind(), execute]) == []
            changed_oid, mode, changed_definition = peer.query(probe)[0]
            assert changed_oid == oid and mode == "r"
            assert " IMMUTABLE PARALLEL RESTRICTED STRICT\n" in changed_definition
            peer.query("ROLLBACK")
            assert peer.query(probe) == [[oid, "s", definition]]
            for sql in (
                f"ALTER FUNCTION {signature} PARALLEL unknown",
                f"ALTER FUNCTION {signature} PARALLEL SAFE PARALLEL UNSAFE",
                "CREATE FUNCTION wire_bad_parallel() RETURNS int PARALLEL unknown RETURN 1",
                "CREATE FUNCTION wire_bad_parallel() RETURNS int PARALLEL SAFE PARALLEL UNSAFE RETURN 1",
            ):
                peer.socket.sendall(parse(sql) + bind() + frame(b"H", b""))
                assert peer.receive() == (b"1", b""), sql
                assert peer.receive() == (b"2", b""), sql
                result = cycle(peer, [execute])
                assert result == [(b"E", "42601")], (sql, result)
            peer.query(changed_definition)
            assert peer.query(probe) == [[oid, "r", changed_definition]]
            peer.query("CREATE OR REPLACE FUNCTION wire_parallel(int) RETURNS int RETURN 7")
            changed_oid, mode, definition = peer.query(probe)[0]
            assert changed_oid == oid and mode == "u" and "PARALLEL" not in definition
            assert peer.query("SELECT wire_parallel(1)") == [["7"]]
        finally:
            if peer.ready_status != b"I":
                peer.query("ROLLBACK")
            peer.query(f"DROP FUNCTION {signature}")


def verify_routine_leakproof_metadata(peers):
    execute = frame(b"E", bytes(5))
    signature = "wire_leakproof(int)"
    probe = (
        "SELECT oid, proleakproof, pg_get_functiondef(oid) FROM pg_proc "
        f"WHERE oid='{signature}'::regprocedure"
    )
    for peer in peers:
        peer.query(
            "CREATE FUNCTION wire_leakproof(int) RETURNS int LANGUAGE SQL "
            "STABLE PARALLEL SAFE STRICT LEAKPROOF COST 5 AS 'SELECT $1'"
        )
        try:
            oid, flag, definition = peer.query(probe)[0]
            assert flag == "t" and " STABLE PARALLEL SAFE STRICT LEAKPROOF COST 5\n" in definition
            peer.query("BEGIN")
            alteration = f"ALTER ROUTINE {signature} NOT LEAKPROOF"
            response = cycle(peer, [parse(alteration), bind(), execute], with_message=True)
            assert response == [], response
            changed_oid, flag, changed_definition = peer.query(probe)[0]
            assert changed_oid == oid and flag == "f" and "LEAKPROOF" not in changed_definition
            peer.query("ROLLBACK")
            assert peer.query(probe) == [[oid, "t", definition]]
            for sql in (
                f"ALTER FUNCTION {signature} LEAKPROOF NOT LEAKPROOF",
                "CREATE FUNCTION wire_bad_leakproof() RETURNS int LEAKPROOF NOT LEAKPROOF RETURN 1",
            ):
                peer.socket.sendall(parse(sql) + bind() + frame(b"H", b""))
                assert peer.receive() == (b"1", b""), sql
                assert peer.receive() == (b"2", b""), sql
                assert cycle(peer, [execute], with_message=True) == [
                    (b"E", "42601", "conflicting or redundant options"),
                ]
            peer.query("CREATE OR REPLACE FUNCTION wire_leakproof(int) RETURNS int RETURN 7")
            changed_oid, flag, changed_definition = peer.query(probe)[0]
            assert changed_oid == oid and flag == "f" and "LEAKPROOF" not in changed_definition
            peer.query(f"ALTER FUNCTION {signature} LEAKPROOF")
            assert peer.query(probe)[0][:2] == [oid, "t"]
            peer.query("CREATE OR REPLACE FUNCTION wire_leakproof(int) RETURNS int NOT LEAKPROOF RETURN 7")
            assert peer.query(probe)[0][:2] == [oid, "f"]
            peer.query(definition)
            assert peer.query(probe) == [[oid, "t", definition]]
            assert peer.query("SELECT wire_leakproof(11), wire_leakproof(NULL)") == [["11", None]]
        finally:
            if peer.ready_status != b"I":
                peer.query("ROLLBACK")
            peer.query(f"DROP FUNCTION {signature}")


def verify_routine_owner_transfer(ports):
    role = "wire_routine_owner"
    signature = "wire_owner_probe(int)"
    probe = (
        "SELECT p.oid, r.rolname, p.proisstrict FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner "
        f"WHERE p.oid = '{signature}'::regprocedure"
    )
    execute = frame(b"E", bytes(5))
    for port in ports:
        with contextlib.closing(RawConnection(port)) as admin:
            admin.query(f"CREATE ROLE {role}")
            admin.query("CREATE FUNCTION wire_owner_probe(int) RETURNS int RETURN coalesce($1, 7)")
            try:
                [[oid, owner, strict]] = admin.query(probe)
                assert (owner, strict) == ("postgres", "f")
                with contextlib.closing(RawConnection(port)) as observer:
                    strict_ddl = parse(f"ALTER FUNCTION {signature} STRICT")
                    transfer = parse(f"ALTER ROUTINE {signature} OWNER TO {role}")
                    admin.query("BEGIN READ ONLY")
                    assert cycle(admin, [transfer, bind(), execute]) == [(b"E", "25006")]
                    admin.query("ROLLBACK")
                    admin.query("BEGIN")
                    assert cycle(admin, [transfer, bind(), execute]) == []
                    assert admin.query(probe) == [[oid, role, "f"]]
                    assert observer.query(probe) == [[oid, "postgres", "f"]]
                    admin.query("ROLLBACK")
                    assert admin.query(probe) == [[oid, "postgres", "f"]]
                    assert cycle(admin, [transfer, bind(), execute]) == []
                    assert cycle(observer, [strict_ddl, bind(), execute]) == []
                    assert observer.query(probe) == [[oid, role, "t"]]
                    assert observer.query("SELECT wire_owner_probe(NULL)") == [[None]]
                    missing = parse(f"ALTER FUNCTION {signature} OWNER TO wire_missing_owner")
                    assert cycle(admin, [missing, bind(), execute]) == [(b"E", "42704")]
                    admin.query(f"ALTER FUNCTION {signature} OWNER TO SESSION_USER")
                    assert observer.query(probe) == [[oid, "postgres", "t"]]
                    observer.query(f"ALTER FUNCTION {signature} OWNER TO CURRENT_USER")
            finally:
                if admin.ready_status != b"I":
                    admin.query("ROLLBACK")
                admin.query(f"DROP FUNCTION {signature}")


def verify_typed_variadic_procedure(peers):
    for peer in peers:
        peer.query(
            "CREATE PROCEDURE wire_variadic_proc(OUT captured text, VARIADIC items int[] DEFAULT ARRAY[7]) "
            "LANGUAGE plpgsql AS $$ BEGIN captured := items::text; END $$"
        )
        try:
            assert peer.query("CALL wire_variadic_proc(NULL, 3, 5)") == [["{3,5}"]]
            assert peer.query("CALL wire_variadic_proc(NULL, VARIADIC '[0:1]={3,5}'::int[])") == [
                ["[0:1]={3,5}"]
            ]
            assert peer.query("CALL wire_variadic_proc(NULL, VARIADIC NULL::int[])") == [[None]]
            misplaced = "CALL wire_variadic_proc(items => ARRAY[3,5], VARIADIC captured => NULL::text)"
            try:
                peer.query(misplaced)
            except WireError as error:
                assert error.sqlstate == "42883", error.fields
                assert error.fields["M"] == (
                    "procedure wire_variadic_proc(items => integer[], captured => text) does not exist"
                ), error.fields
                assert error.fields["H"] == (
                    "The VARIADIC parameter must be placed last, even when using argument names."
                ), error.fields
            else:
                raise AssertionError(misplaced)
            for arguments, needs_variadic_hint in (
                ("captured => NULL, items => ARRAY[3,5]", True),
                ("captured => NULL", True),
                ("unknown_slot => NULL, items => ARRAY[3,5]", False),
            ):
                missing = "CALL wire_variadic_proc(" + arguments + ")"
                try:
                    peer.query(missing)
                except WireError as error:
                    assert error.sqlstate == "42883", error.fields
                    hint = "This call would be correct if the variadic array were labeled VARIADIC and placed last."
                    assert (error.fields.get("H") == hint) == needs_variadic_hint, error.fields
                else:
                    raise AssertionError(missing)
            inputs = ["3"] * 99
            accepted = "CALL wire_variadic_proc(NULL, " + ",".join(inputs) + ")"
            assert peer.query(accepted) == [["{" + ",".join(inputs) + "}"]]
            for extra, state in (("3", "54023"), ("wire_missing_input", "42703")):
                oversized = "CALL wire_variadic_proc(NULL, " + ",".join([*inputs, extra]) + ")"
                try:
                    peer.query(oversized)
                except WireError as error:
                    assert error.sqlstate == state, error.fields
                else:
                    raise AssertionError(oversized)
            peer.query(
                "DO $$ DECLARE captured text; BEGIN "
                "CALL wire_variadic_proc(captured, 3, 5); "
                "IF captured IS DISTINCT FROM '{3,5}' THEN "
                "RAISE EXCEPTION 'unexpected variadic CALL output'; END IF; END $$"
            )
        finally:
            peer.query("DROP PROCEDURE wire_variadic_proc(int[])")
        peer.query("CREATE PROCEDURE public.abs(VARIADIC items int[]) LANGUAGE plpgsql "
                   "AS $$ BEGIN IF items IS DISTINCT FROM ARRAY[3,5] THEN "
                   "RAISE EXCEPTION 'unexpected array'; END IF; END $$")
        try:
            peer.query("CALL abs(VARIADIC ARRAY[3,5])")
        finally:
            peer.query("DROP PROCEDURE public.abs(int[])")


def verify_alter_routine_attributes(peers):
    statement = b"routine_attributes"
    execute = frame(b"E", bytes(5))
    close = frame(b"C", b"S" + statement + b"\0")
    probe = (
        "SELECT oid, provolatile, proisstrict, obj_description(oid, 'pg_proc') FROM pg_proc "
        "WHERE oid='wire_alter_routine(int)'::regprocedure"
    )
    estimate = [(b"D", struct.pack("!Hii", 1, 4, 19))]
    null_result = [(b"D", struct.pack("!Hi", 1, -1))]
    for peer in peers:
        peer.query("CREATE FUNCTION wire_alter_routine(x int) RETURNS int RETURN coalesce(x, 19)")
        peer.query("COMMENT ON FUNCTION wire_alter_routine(int) IS 'preserved'")
        try:
            oid, *metadata = peer.query(probe)[0]
            assert metadata == ["v", "f", "preserved"], metadata
            assert cycle(peer, [parse("SELECT wire_alter_routine($1)", name=statement)]) == []
            call = [bind((None,), (1,), (1,), statement), execute]
            assert cycle(peer, call) == estimate
            peer.query("BEGIN")
            peer.query("ALTER ROUTINE public.wire_alter_routine(integer) IMMUTABLE STRICT")
            assert peer.query(probe) == [[oid, "i", "t", "preserved"]]
            assert cycle(peer, call) == null_result
            peer.query("ROLLBACK")
            assert peer.query(probe) == [[oid, "v", "f", "preserved"]]
            assert cycle(peer, call) == estimate
            assert cycle(peer, [parse("ALTER FUNCTION wire_alter_routine STRICT STABLE"),
                                bind(), execute]) == []
            assert peer.query(probe) == [[oid, "s", "t", "preserved"]]
            assert cycle(peer, call) == null_result
            assert cycle(peer, [parse("ALTER FUNCTION wire_alter_routine(int) CALLED ON NULL INPUT"),
                                bind(), execute]) == []
            assert peer.query(probe) == [[oid, "s", "f", "preserved"]]
            assert cycle(peer, call) == estimate
            peer.query("BEGIN READ ONLY")
            assert cycle(peer, [parse("ALTER FUNCTION wire_alter_routine(int) VOLATILE"),
                                bind(), execute]) == [(b"E", "25006")]
            peer.query("ROLLBACK")
            assert peer.query(probe) == [[oid, "s", "f", "preserved"]]
            assert cycle(peer, [close]) == []
        finally:
            if peer.ready_status != b"I":
                peer.query("ROLLBACK")
            peer.query("DROP FUNCTION wire_alter_routine(int)")


def verify_stored_routine_comments(peers):
    description = (
        "SELECT obj_description('wire_routine_comment(int)'::regprocedure, 'pg_proc'), "
        "(SELECT description FROM pg_description WHERE classoid='pg_proc'::regclass "
        "AND objoid='wire_routine_comment(int)'::regprocedure AND objsubid=0)"
    )
    for peer in peers:
        for sql, message in (
            ("COMMENT ON FUNCTION public.wire_missing_comment(int,text) IS 'x'",
             "function public.wire_missing_comment(integer, text) does not exist"),
            ("COMMENT ON ROUTINE wire_missing_comment IS 'x'",
             'could not find a function named "wire_missing_comment"'),
            ('COMMENT ON ROUTINE public."Missing Comment" IS NULL',
             'could not find a function named "public.Missing Comment"'),
        ):
            response = cycle(peer, [parse(sql), bind(), frame(b"E", bytes(5))], with_message=True)
            assert response == [(b"E", "42883", message)], response
        peer.query("CREATE FUNCTION wire_routine_comment(x int) RETURNS int RETURN x")
        try:
            peer.query("COMMENT ON FUNCTION wire_routine_comment(int) IS 'routine ''comment'''")
            assert peer.query(description) == [["routine 'comment'", "routine 'comment'"]]
            peer.query("BEGIN")
            peer.query("COMMENT ON ROUTINE wire_routine_comment IS NULL")
            assert peer.query(description) == [[None, None]]
            peer.query("ROLLBACK")
            peer.query("CREATE OR REPLACE FUNCTION wire_routine_comment(x int) RETURNS int RETURN x+1")
            assert peer.query(description) == [["routine 'comment'", "routine 'comment'"]]
            assert peer.query("SELECT wire_routine_comment(3)") == [["4"]]
            peer.query("COMMENT ON FUNCTION wire_routine_comment(int) IS ''")
            assert peer.query(description) == [[None, None]]
        finally:
            peer.query("DROP FUNCTION wire_routine_comment(int)")
        peer.query("CREATE FUNCTION wire_routine_comment() RETURNS int RETURN 1")
        peer.query("CREATE FUNCTION wire_routine_comment(int) RETURNS int RETURN $1")
        try:
            for kind in ("function", "routine"):
                try:
                    peer.query(f"COMMENT ON {kind} public.wire_routine_comment IS NULL")
                except WireError as error:
                    assert error.sqlstate == "42725", error
                    assert error.fields["M"] == (
                        f'{kind} name "public.wire_routine_comment" is not unique'
                    ), error
                    assert error.fields["H"] == (
                        f"Specify the argument list to select the {kind} unambiguously."
                    ), error
                else:
                    raise AssertionError(f"COMMENT ON {kind} accepted an ambiguous name")
        finally:
            peer.query("DROP FUNCTION wire_routine_comment(), wire_routine_comment(int)")


def verify_sql_standard_routine_bodies(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_inline_source (n int)")
        peer.query("INSERT INTO wire_inline_source VALUES (40)")
        peer.query("CREATE SEQUENCE wire_inline_sequence")
        peer.query("CREATE FUNCTION wire_inline_return(x int) RETURNS int RETURN x + 1")
        peer.query(
            "CREATE FUNCTION wire_inline_named(x int) RETURNS int "
            "BEGIN ATOMIC SELECT x + 1; END"
        )
        peer.query(
            "CREATE FUNCTION wire_inline_atomic(int) RETURNS int BEGIN ATOMIC "
            "SELECT $1 + 1; SELECT n + $1 FROM wire_inline_source; END"
        )
        peer.query(
            "CREATE FUNCTION wire_inline_next() RETURNS bigint RETURN nextval('wire_inline_sequence')"
        )
        try:
            assert peer.query("SELECT wire_inline_return(3), wire_inline_atomic(2)") == [["4", "42"]]
            assert peer.query(
                "SELECT prosrc = '', prosqlbody IS NOT NULL FROM pg_proc "
                "WHERE oid='wire_inline_return(int)'::regprocedure"
            ) == [["t", "t"]]
            response = cycle(peer, [parse(
                "SELECT pg_get_expr(prosqlbody, 0) FROM pg_proc "
                "WHERE oid='wire_inline_return(int)'::regprocedure"
            ), bind(), frame(b"E", bytes(5))], with_message=True)
            assert len(response) == 1 and response[0][:2] == (b"E", "22023"), response
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_inline_return(int)'::regprocedure)"
            )[0][0]
            assert "RETURN (x + 1)" in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_inline_return(4)") == [["5"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_inline_named(int)'::regprocedure)"
            )[0][0]
            assert "BEGIN ATOMIC\n SELECT (x + 1);\nEND" in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_inline_named(4)") == [["5"]]
            response = cycle(peer, [parse("DROP TABLE wire_inline_source"),
                                    bind(), frame(b"E", bytes(5))], with_message=True)
            assert len(response) == 1 and response[0][:2] == (b"E", "2BP01"), response
            try:
                peer.query("DROP SEQUENCE wire_inline_sequence")
            except WireError as error:
                assert error.sqlstate == "2BP01", error
            else:
                raise AssertionError("DROP SEQUENCE accepted despite a bound routine dependency")
            assert peer.query("SELECT wire_inline_next()") == [["1"]]
        finally:
            peer.query("DROP FUNCTION wire_inline_next()")
            peer.query("DROP FUNCTION wire_inline_atomic(int)")
            peer.query("DROP FUNCTION wire_inline_named(int)")
            peer.query("DROP FUNCTION wire_inline_return(int)")
            peer.query("DROP SEQUENCE wire_inline_sequence")
            peer.query("DROP TABLE wire_inline_source")


def verify_sql_standard_routine_dml(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_inline_dml (n int PRIMARY KEY, a int[])")
        peer.query(
            "CREATE FUNCTION wire_inline_mutate(x int) RETURNS int BEGIN ATOMIC "
            "INSERT INTO wire_inline_dml VALUES (x), (x+1); "
            "UPDATE wire_inline_dml SET n=n+10 WHERE n=x; "
            "DELETE FROM wire_inline_dml WHERE n=x+1; "
            "RETURN 0; SELECT n FROM wire_inline_dml WHERE n=x+10; END"
        )
        peer.query(
            "CREATE FUNCTION wire_inline_delete(x int) RETURNS SETOF int BEGIN ATOMIC "
            "DELETE FROM wire_inline_dml WHERE n>=x RETURNING n; END"
        )
        peer.query(
            "CREATE FUNCTION wire_inline_upsert(x int) RETURNS int BEGIN ATOMIC "
            "INSERT INTO wire_inline_dml(n) VALUES (x) ON CONFLICT (n) WHERE a IS NULL "
            "DO UPDATE SET n=excluded.n+1 WHERE excluded.n>=x RETURNING n; END"
        )
        peer.query(
            "CREATE FUNCTION wire_inline_subscript(x int) RETURNS int BEGIN ATOMIC "
            "INSERT INTO wire_inline_dml(a[2],n,a[3]) VALUES (20, x, 30) RETURNING a[2]; END"
        )
        peer.query(
            "CREATE FUNCTION wire_inline_subscript_update(x int) RETURNS int BEGIN ATOMIC "
            "UPDATE wire_inline_dml SET a[2]=a[2]+2, a[3:4]=ARRAY[30,40] "
            "WHERE n=x RETURNING a[2]; END"
        )
        peer.query(
            "CREATE FUNCTION wire_inline_returning(x int) RETURNS int BEGIN ATOMIC "
            "UPDATE wire_inline_dml SET n=n+1 WHERE n=x "
            "AND EXISTS (SELECT 1 WHERE wire_inline_dml.n=x) "
            "RETURNING WITH (OLD AS before) before.n + new.n; END"
        )
        try:
            assert peer.query("SELECT wire_inline_mutate(5)") == [["15"]]
            assert peer.query("SELECT wire_inline_mutate(6)") == [["16"]]
            assert peer.query("SELECT v FROM wire_inline_delete(15) v ORDER BY v") == [["15"], ["16"]]
            assert peer.query("SELECT count(*) FROM wire_inline_dml") == [["0"]]
            peer.query("ALTER TABLE wire_inline_dml RENAME COLUMN n TO renamed")
            peer.query("ALTER TABLE wire_inline_dml ADD COLUMN n int DEFAULT -1")
            peer.query("ALTER TABLE wire_inline_dml RENAME COLUMN a TO renamed_array")
            peer.query("ALTER TABLE wire_inline_dml ADD COLUMN a int[] DEFAULT ARRAY[99]")
            assert peer.query("SELECT wire_inline_mutate(7)") == [["17"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_inline_upsert(int)'::regprocedure)"
            )[0][0]
            assert "ON CONFLICT(renamed)" in definition, definition
            assert "renamed_array IS NULL" in definition, definition
            assert "excluded.renamed" in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_inline_upsert(17)") == [["18"]]
            assert peer.query("SELECT renamed, n FROM wire_inline_dml") == [["18", "-1"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_inline_delete(int)'::regprocedure)"
            )[0][0]
            assert (
                " DELETE FROM wire_inline_dml\n"
                "   WHERE (wire_inline_dml.renamed >= wire_inline_delete.x)\n"
                "   RETURNING wire_inline_dml.renamed AS n;\n"
            ) in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_inline_delete(17)") == [["18"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_inline_mutate(int)'::regprocedure)"
            )[0][0]
            assert "INSERT INTO wire_inline_dml (renamed) VALUES" in definition, definition
            assert "UPDATE wire_inline_dml SET renamed =" in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_inline_mutate(8)") == [["18"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_inline_returning(int)'::regprocedure)"
            )[0][0]
            assert (
                "RETURNING WITH (OLD AS before) (before.renamed + new.renamed);"
            ) in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_inline_returning(18)") == [["37"]]
            assert peer.query("SELECT wire_inline_delete(19)") == [["19"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_inline_subscript(int)'::regprocedure)"
            )[0][0]
            assert "(renamed_array[2], renamed, renamed_array[3])" in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_inline_subscript(30)") == [["20"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_inline_subscript_update(int)'::regprocedure)"
            )[0][0]
            assert "SET renamed_array[2] =" in definition, definition
            assert ", renamed_array[3:4] =" in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_inline_subscript_update(30)") == [["22"]]
            assert peer.query(
                "SELECT renamed, renamed_array[2], renamed_array[3], renamed_array[4], n, a[1] "
                "FROM wire_inline_dml"
            ) == [
                ["30", "22", "30", "40", "-1", "99"]
            ]
        finally:
            peer.query("DROP FUNCTION wire_inline_returning(int)")
            peer.query("DROP FUNCTION wire_inline_subscript_update(int)")
            peer.query("DROP FUNCTION wire_inline_subscript(int)")
            peer.query("DROP FUNCTION wire_inline_upsert(int)")
            peer.query("DROP FUNCTION wire_inline_delete(int)")
            peer.query("DROP FUNCTION wire_inline_mutate(int)")
            peer.query("DROP TABLE wire_inline_dml")

        peer.query("CREATE TABLE wire_inline_input (n int DEFAULT 30)")
        peer.query(
            "CREATE FUNCTION wire_inline_input(x int) RETURNS int BEGIN ATOMIC "
            "INSERT INTO wire_inline_input(n) SELECT x; "
            "INSERT INTO wire_inline_input DEFAULT VALUES RETURNING n; END"
        )
        try:
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_inline_input(int)'::regprocedure)"
            )[0][0]
            assert "INSERT INTO wire_inline_input DEFAULT VALUES\n" in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_inline_input(5)") == [["30"]]
            assert peer.query("SELECT n FROM wire_inline_input ORDER BY n") == [["5"], ["30"]]
        finally:
            peer.query("DROP FUNCTION wire_inline_input(int)")
            peer.query("DROP TABLE wire_inline_input")


def verify_sql_standard_routine_joined_dml(peers):
    for peer in peers:
        peer.query(
            "CREATE TABLE wire_joined_target (n int PRIMARY KEY, v int, snapshot text, spare text)"
        )
        peer.query("CREATE TABLE wire_joined_source (n int, v int)")
        peer.query("CREATE TABLE wire_joined_filter (n int)")
        peer.query("INSERT INTO wire_joined_target VALUES (1, 0, NULL, 'kept'), (2, 0, NULL, NULL)")
        peer.query("INSERT INTO wire_joined_source VALUES (1, 30), (2, 40)")
        peer.query("INSERT INTO wire_joined_filter VALUES (1)")
        peer.query(
            "CREATE FUNCTION wire_joined_update() RETURNS int BEGIN ATOMIC "
            "WITH incoming(k, amt) AS MATERIALIZED (SELECT n, v FROM wire_joined_source) "
            "UPDATE wire_joined_target AS t SET v=s.amt "
            "FROM incoming AS s JOIN wire_joined_filter AS f ON f.n=s.k "
            "WHERE t.n=s.k RETURNING s.amt; END"
        )
        peer.query(
            "CREATE FUNCTION wire_joined_delete() RETURNS int BEGIN ATOMIC "
            "DELETE FROM wire_joined_target AS t USING wire_joined_source AS s "
            "WHERE t.n=s.n AND t.v=s.v RETURNING s.v; END"
        )
        peer.query(
            "CREATE FUNCTION wire_joined_snapshot() RETURNS text BEGIN ATOMIC "
            "UPDATE wire_joined_target AS t SET snapshot=row_to_json(t)::text "
            "FROM wire_joined_filter AS f WHERE t.n=f.n RETURNING snapshot; END"
        )
        peer.query(
            "CREATE FUNCTION wire_joined_source_snapshot() RETURNS text BEGIN ATOMIC "
            "UPDATE wire_joined_target AS t SET snapshot=row_to_json(s)::text "
            "FROM wire_joined_source AS s WHERE t.n=s.n AND t.n=1 RETURNING snapshot; END"
        )
        peer.query(
            "CREATE FUNCTION wire_joined_source_tableoid() RETURNS int BEGIN ATOMIC "
            "UPDATE wire_joined_target AS t SET v=c.tableoid::int "
            "FROM pg_catalog.pg_class AS c WHERE c.oid='wire_joined_target'::regclass "
            "AND t.n=1 RETURNING v; END"
        )
        try:
            peer.query("ALTER TABLE wire_joined_target RENAME COLUMN spare TO renamed_spare")
            expected = [['{"n":1,"v":0,"snapshot":null,"renamed_spare":"kept"}']]
            peer.query("BEGIN")
            assert peer.query("SELECT wire_joined_snapshot()") == expected
            peer.query("ROLLBACK")
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_joined_snapshot()'::regprocedure)"
            )[0][0]
            assert "row_to_json" in definition, definition
            peer.query(definition)
            assert peer.query("SELECT wire_joined_snapshot()") == expected
            peer.query("ALTER TABLE wire_joined_source RENAME COLUMN v TO amount")
            peer.query("ALTER TABLE wire_joined_source ADD COLUMN v int DEFAULT -1")
            expected_source = [['{"n":1,"amount":30,"v":-1}']]
            assert peer.query("SELECT wire_joined_source_snapshot()") == expected_source
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_joined_source_snapshot()'::regprocedure)"
            )[0][0]
            peer.query(definition)
            assert peer.query("SELECT wire_joined_source_snapshot()") == expected_source
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_joined_source_tableoid()'::regprocedure)"
            )[0][0]
            assert ".tableoid" in definition, definition
            assert "'wire_joined_target'::regclass" in definition.replace('"', ""), definition
            peer.query(definition)
            assert peer.query("SELECT wire_joined_source_tableoid()") == [["1259"]]
            for name in ("wire_joined_update", "wire_joined_delete"):
                definition = peer.query(f"SELECT pg_get_functiondef('{name}()'::regprocedure)")[0][0]
                assert "amount" in definition, definition
                if name == "wire_joined_update":
                    assert "WITH " in definition and "MATERIALIZED" in definition, definition
                peer.query(definition)
                assert peer.query(f"SELECT {name}()") == [["30"]]
            peer.query("ALTER TABLE wire_joined_source DROP COLUMN v")
            assert peer.query("SELECT n, v FROM wire_joined_target") == [["2", "0"]]
        finally:
            peer.query("DROP FUNCTION wire_joined_source_tableoid()")
            peer.query("DROP FUNCTION wire_joined_source_snapshot()")
            peer.query("DROP FUNCTION wire_joined_snapshot()")
            peer.query("DROP FUNCTION wire_joined_update()")
            peer.query("DROP FUNCTION wire_joined_delete()")
            peer.query("DROP TABLE wire_joined_target, wire_joined_source, wire_joined_filter")


def verify_sql_standard_routine_row_assignment(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_star_dest (a int, b text)")
        peer.query("CREATE TABLE wire_star_src (a int, b text)")
        peer.query("INSERT INTO wire_star_dest VALUES (0,'old')")
        peer.query("INSERT INTO wire_star_src VALUES (7,'new')")
        try:
            peer.query(
                "CREATE FUNCTION wire_star_copy() RETURNS int BEGIN ATOMIC "
                "UPDATE wire_star_dest SET (a,b)=ROW(wire_star_src.*) "
                "FROM wire_star_src RETURNING wire_star_dest.a; END"
            )
            assert peer.query("SELECT wire_star_copy()") == [["7"]]
            assert peer.query("SELECT a,b FROM wire_star_dest") == [["7", "new"]]
            peer.query("ALTER TABLE wire_star_src ADD COLUMN spare int DEFAULT 3")
            peer.query("ALTER TABLE wire_star_src RENAME COLUMN a TO amount")
            peer.query("UPDATE wire_star_src SET amount=8,b='renamed'")
            assert peer.query("SELECT wire_star_copy()") == [["8"]]
            assert peer.query("SELECT a,b FROM wire_star_dest") == [["8", "renamed"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_star_copy()'::regprocedure)"
            )[0][0]
            peer.query(definition)
            peer.query("UPDATE wire_star_src SET amount=9,b='recreated'")
            assert peer.query("SELECT wire_star_copy()") == [["9"]]
            assert peer.query("SELECT a,b FROM wire_star_dest") == [["9", "recreated"]]
            peer.query(
                "CREATE FUNCTION wire_star_subquery() RETURNS int BEGIN ATOMIC "
                "INSERT INTO wire_star_dest VALUES (10,'updated') RETURNING a; "
                "UPDATE wire_star_dest SET (b,a)=(SELECT b || '!', a+1) WHERE a=10 RETURNING a; END"
            )
            assert peer.query("SELECT wire_star_subquery()") == [["11"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_star_subquery()'::regprocedure)"
            )[0][0]
            peer.query(definition)
            assert peer.query("SELECT wire_star_subquery()") == [["11"]]
            assert peer.query("SELECT DISTINCT a,b FROM wire_star_dest ORDER BY a") == [
                ["9", "recreated"], ["11", "updated!"]
            ]
            peer.query("ALTER TABLE wire_star_dest ADD COLUMN items int[] DEFAULT ARRAY[0]")
            peer.query(
                "CREATE FUNCTION wire_star_subscripts() RETURNS int BEGIN ATOMIC "
                "UPDATE wire_star_dest SET (items[1],b)=(SELECT 10,'first'), "
                "(a,items[1])=(SELECT 9,40) WHERE a=9 RETURNING items[1]; END"
            )
            assert peer.query("SELECT wire_star_subscripts()") == [["40"]]
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_star_subscripts()'::regprocedure)"
            )[0][0]
            peer.query(definition)
            assert peer.query("SELECT wire_star_subscripts()") == [["40"]]
        finally:
            peer.query("DROP FUNCTION IF EXISTS wire_star_subscripts()")
            peer.query("DROP FUNCTION IF EXISTS wire_star_subquery()")
            peer.query("DROP FUNCTION IF EXISTS wire_star_copy()")
            peer.query("DROP TABLE wire_star_dest, wire_star_src")


def verify_sql_standard_routine_excluded_row(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_excluded_row (id int PRIMARY KEY, b text, c int)")
        peer.query("INSERT INTO wire_excluded_row VALUES (1,'old',2)")
        try:
            peer.query(
                "CREATE FUNCTION wire_excluded_copy() RETURNS text BEGIN ATOMIC "
                "INSERT INTO wire_excluded_row VALUES (1,'incoming',3) ON CONFLICT (id) "
                "DO UPDATE SET (b,c)=(SELECT row_to_json(excluded)::text, excluded.c+1) "
                "RETURNING b; END"
            )
            expected = [['{"id":1,"b":"incoming","c":3}']]
            assert peer.query("SELECT wire_excluded_copy()") == expected
            definition = peer.query(
                "SELECT pg_get_functiondef('wire_excluded_copy()'::regprocedure)"
            )[0][0]
            peer.query(definition)
            assert peer.query("SELECT wire_excluded_copy()") == expected
            assert peer.query("SELECT c FROM wire_excluded_row") == [["4"]]
        finally:
            peer.query("DROP FUNCTION IF EXISTS wire_excluded_copy()")
            peer.query("DROP TABLE wire_excluded_row")


def verify_sql_standard_routine_column_drop(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_inline_columns (n int, k int, unused int)")
        peer.query("INSERT INTO wire_inline_columns VALUES (42,7,9)")
        peer.query(
            "CREATE FUNCTION wire_inline_column() RETURNS int "
            "BEGIN ATOMIC SELECT n FROM wire_inline_columns; END"
        )
        peer.query("CREATE FUNCTION wire_inline_caller() RETURNS int RETURN wire_inline_column()")
        peer.query("CREATE VIEW wire_inline_view AS SELECT wire_inline_caller() AS v")
        peer.query("ALTER TABLE wire_inline_columns ALTER COLUMN k SET DEFAULT wire_inline_caller()")
        peer.query("CREATE TABLE wire_inline_default (n int DEFAULT wire_inline_caller())")
        peer.query("ALTER TABLE wire_inline_columns DROP COLUMN unused")
        assert peer.query("SELECT v FROM wire_inline_view") == [["42"]]
        try:
            peer.query("ALTER TABLE wire_inline_columns DROP COLUMN n")
        except WireError as error:
            assert error.sqlstate == "2BP01", error
        else:
            raise AssertionError("DROP COLUMN accepted despite a bound routine dependency")
        peer.query("BEGIN")
        peer.query("ALTER TABLE wire_inline_columns DROP COLUMN n CASCADE")
        assert peer.query(
            "SELECT to_regprocedure('wire_inline_column()'), "
            "to_regprocedure('wire_inline_caller()'), to_regclass('wire_inline_view')"
        ) == [[None, None, None]]
        assert peer.query("INSERT INTO wire_inline_default DEFAULT VALUES RETURNING n") == [[None]]
        assert peer.query("INSERT INTO wire_inline_columns DEFAULT VALUES RETURNING k") == [[None]]
        peer.query("ROLLBACK")
        assert peer.query("SELECT v FROM wire_inline_view") == [["42"]]
        peer.query("ALTER TABLE wire_inline_columns DROP COLUMN n CASCADE")
        assert peer.query("INSERT INTO wire_inline_default DEFAULT VALUES RETURNING n") == [[None]]
        assert peer.query("INSERT INTO wire_inline_columns DEFAULT VALUES RETURNING k") == [[None]]
        assert peer.query("SELECT k FROM wire_inline_columns ORDER BY k NULLS LAST") == [["7"], [None]]
        peer.query("DROP TABLE wire_inline_default, wire_inline_columns")


def verify_sql_standard_routine_mixed_cascade(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_inline_chain (n int, keep int)")
        peer.query("INSERT INTO wire_inline_chain VALUES (42,7)")
        peer.query("CREATE VIEW wire_inline_chain_base AS SELECT n FROM wire_inline_chain")
        peer.query(
            "CREATE FUNCTION wire_inline_chain_read() RETURNS int "
            "BEGIN ATOMIC SELECT n FROM wire_inline_chain_base; END"
        )
        peer.query("CREATE VIEW wire_inline_chain_view AS SELECT wire_inline_chain_read() AS v")
        peer.query(
            "CREATE FUNCTION wire_inline_chain_tail() RETURNS int "
            "BEGIN ATOMIC SELECT v FROM wire_inline_chain_view; END"
        )
        peer.query("CREATE VIEW wire_inline_chain_keep AS SELECT keep FROM wire_inline_chain")
        assert peer.query("SELECT wire_inline_chain_tail()") == [["42"]]
        peer.query("BEGIN")
        peer.query("ALTER TABLE wire_inline_chain DROP COLUMN n CASCADE")
        assert peer.query(
            "SELECT to_regclass('wire_inline_chain_base'), to_regprocedure('wire_inline_chain_read()'), "
            "to_regclass('wire_inline_chain_view'), to_regprocedure('wire_inline_chain_tail()')"
        ) == [[None, None, None, None]]
        assert peer.query("SELECT keep FROM wire_inline_chain_keep") == [["7"]]
        peer.query("ROLLBACK")
        assert peer.query("SELECT wire_inline_chain_tail()") == [["42"]]
        peer.query("ALTER TABLE wire_inline_chain DROP COLUMN n CASCADE")
        assert peer.query(
            "SELECT to_regclass('wire_inline_chain_base'), to_regprocedure('wire_inline_chain_tail()')"
        ) == [[None, None]]
        assert peer.query("SELECT keep FROM wire_inline_chain_keep") == [["7"]]
        peer.query("DROP VIEW wire_inline_chain_keep")
        peer.query("DROP TABLE wire_inline_chain")


def verify_sql_standard_routine_drop_roots(peers):
    for peer in peers:
        for root, sql in (
            ("FUNCTION wire_inline_root()", "CREATE FUNCTION wire_inline_root() RETURNS bigint RETURN 42"),
            ("SEQUENCE wire_inline_root", "CREATE SEQUENCE wire_inline_root START 42"),
        ):
            peer.query(sql)
            expression = "wire_inline_root()" if root.startswith("FUNCTION") else "nextval('wire_inline_root')"
            peer.query(f"CREATE VIEW wire_inline_root_view AS SELECT {expression} AS v")
            peer.query(
                "CREATE FUNCTION wire_inline_root_reader() RETURNS bigint "
                "BEGIN ATOMIC SELECT v FROM wire_inline_root_view; END"
            )
            sequence_root = root.startswith("SEQUENCE")
            direct = ", direct bigint DEFAULT nextval('wire_inline_root')" if sequence_root else ""
            peer.query(
                f"CREATE TABLE wire_inline_root_default (v bigint DEFAULT wire_inline_root_reader(){direct})"
            )
            assert peer.query("SELECT wire_inline_root_reader()") == [["42"]]
            try:
                peer.query(f"DROP {root}")
            except WireError as error:
                assert error.sqlstate == "2BP01", error
            else:
                raise AssertionError(f"DROP {root} accepted despite bound dependents")
            peer.query(f"DROP {root} CASCADE")
            assert peer.query(
                "SELECT to_regclass('wire_inline_root_view'), to_regprocedure('wire_inline_root_reader()')"
            ) == [[None, None]]
            columns = "v,direct" if sequence_root else "v"
            expected = [[None, None]] if sequence_root else [[None]]
            assert peer.query(f"INSERT INTO wire_inline_root_default DEFAULT VALUES RETURNING {columns}") == expected
            peer.query("DROP TABLE wire_inline_root_default")


def verify_routine_catalog_dependencies(peers):
    dependency_sql = (
        "SELECT caller.proname, callee.proname, dep.objsubid, dep.refobjsubid, dep.deptype "
        "FROM pg_depend dep JOIN pg_proc caller ON caller.oid=dep.objid "
        "JOIN pg_proc callee ON callee.oid=dep.refobjid "
        "WHERE dep.classid='pg_proc'::regclass AND dep.refclassid='pg_proc'::regclass "
        "AND caller.proname IN ('routine_dep_body','routine_dep_default','routine_dep_text') "
        "ORDER BY caller.proname"
    )
    expected = [["routine_dep_body", "routine_dep_seed", "0", "0", "n"],
                ["routine_dep_default", "routine_dep_seed", "0", "0", "n"]]
    for peer in peers:
        peer.query("CREATE FUNCTION routine_dep_seed() RETURNS int LANGUAGE SQL RETURN 7")
        peer.query("CREATE FUNCTION routine_dep_body(n int DEFAULT routine_dep_seed()) RETURNS int "
                   "LANGUAGE SQL RETURN n+routine_dep_seed()+routine_dep_seed()")
        peer.query("CREATE FUNCTION routine_dep_default(n int DEFAULT routine_dep_seed()) RETURNS int "
                   "LANGUAGE SQL RETURN n")
        peer.query("CREATE FUNCTION routine_dep_text() RETURNS int LANGUAGE SQL AS $$ SELECT routine_dep_seed() $$")
        assert peer.query(dependency_sql) == expected
        peer.query("BEGIN")
        peer.query("SAVEPOINT routine_cascade")
        peer.query("DROP ROUTINE routine_dep_seed() CASCADE")
        assert peer.query(dependency_sql) == []
        assert peer.query("SELECT to_regprocedure('routine_dep_text()') IS NOT NULL") == [["t"]]
        peer.query("ROLLBACK TO SAVEPOINT routine_cascade")
        assert peer.query(dependency_sql) == expected
        peer.query("COMMIT")
        peer.query("DROP FUNCTION routine_dep_text()")
        peer.query("DROP FUNCTION routine_dep_seed() CASCADE")


def verify_routine_namespace_and_language_dependencies(peers):
    dependency_sql = """
        SELECT d.refclassid::regclass::text, coalesce(n.nspname, l.lanname),
               d.objsubid, d.refobjsubid, d.deptype
        FROM pg_depend d JOIN pg_proc p ON d.objid = p.oid
        LEFT JOIN pg_namespace n ON d.refclassid = 'pg_namespace'::regclass AND d.refobjid = n.oid
        LEFT JOIN pg_language l ON d.refclassid = 'pg_language'::regclass AND d.refobjid = l.oid
        WHERE d.classid = 'pg_proc'::regclass AND p.proname = 'routine_dep_declaration'
        ORDER BY 1
    """
    public = ["pg_namespace", "public", "0", "0", "n"]
    plpgsql = ["pg_language", "plpgsql", "0", "0", "n"]
    for peer in peers:
        peer.query("CREATE FUNCTION public.routine_dep_declaration() RETURNS int LANGUAGE SQL RETURN 7")
        try:
            assert peer.query(dependency_sql) == [public]
            peer.query("BEGIN")
            try:
                peer.query("SAVEPOINT routine_declaration")
                peer.query("CREATE OR REPLACE FUNCTION public.routine_dep_declaration() RETURNS int "
                           "LANGUAGE plpgsql AS $$ BEGIN RETURN 7; END $$")
                assert peer.query(dependency_sql) == [plpgsql, public]
                peer.query("ALTER FUNCTION public.routine_dep_declaration() SET SCHEMA pg_catalog")
                assert peer.query(dependency_sql) == [plpgsql]
                peer.query("DROP FUNCTION pg_catalog.routine_dep_declaration()")
                assert peer.query(dependency_sql) == []
                peer.query("ROLLBACK TO SAVEPOINT routine_declaration")
                assert peer.query(dependency_sql) == [public]
            finally:
                peer.query("ROLLBACK")
        finally:
            peer.query("DROP FUNCTION public.routine_dep_declaration()")
        assert peer.query(dependency_sql) == []


def verify_routine_relation_catalog_dependencies(peers):
    dependency_sql = (
        "SELECT p.proname, c.relname, d.refobjsubid, d.deptype "
        "FROM pg_depend d JOIN pg_proc p ON p.oid=d.objid JOIN pg_class c ON c.oid=d.refobjid "
        "WHERE d.classid='pg_proc'::regclass AND d.refclassid='pg_class'::regclass "
        "AND p.proname IN ('routine_rel_columns','routine_rel_count','routine_rel_regclass','routine_rel_seq') "
        "ORDER BY p.proname,c.relname,d.refobjsubid"
    )
    sequence_row = ["routine_rel_seq", "routine_rel_sequence", "0", "n"]
    expected = [["routine_rel_columns", "routine_rel_input", "1", "n"],
                ["routine_rel_columns", "routine_rel_input", "2", "n"],
                ["routine_rel_count", "routine_rel_input", "0", "n"],
                ["routine_rel_regclass", "routine_rel_input", "0", "n"], sequence_row]
    for peer in peers:
        peer.query("CREATE TABLE routine_rel_input (v int, extra int)")
        peer.query("CREATE SEQUENCE routine_rel_sequence")
        peer.query("CREATE FUNCTION routine_rel_columns(r regclass DEFAULT 'routine_rel_input'::regclass) "
                   "RETURNS int LANGUAGE SQL BEGIN ATOMIC SELECT v+extra FROM routine_rel_input LIMIT 1; END")
        peer.query("CREATE FUNCTION routine_rel_count() RETURNS bigint LANGUAGE SQL "
                   "BEGIN ATOMIC SELECT count(*) FROM routine_rel_input; END")
        peer.query("CREATE FUNCTION routine_rel_regclass(r regclass DEFAULT 'routine_rel_input'::regclass) "
                   "RETURNS regclass LANGUAGE SQL RETURN r")
        peer.query("CREATE FUNCTION routine_rel_seq() RETURNS bigint LANGUAGE SQL "
                   "RETURN nextval('routine_rel_sequence')")
        assert peer.query(dependency_sql) == expected
        peer.query("BEGIN")
        peer.query("DROP TABLE routine_rel_input CASCADE")
        assert peer.query(dependency_sql) == [sequence_row]
        peer.query("ROLLBACK")
        assert peer.query(dependency_sql) == expected
        peer.query("DROP TABLE routine_rel_input CASCADE")
        peer.query("DROP SEQUENCE routine_rel_sequence CASCADE")
        assert peer.query(dependency_sql) == []


def verify_view_rule_catalog_dependencies(peers):
    dependency_sql = (
        "SELECT r.rulename, d.refclassid::regclass::text, "
        "CASE WHEN d.refclassid='pg_proc'::regclass THEN d.refobjid::regprocedure::text "
        "ELSE d.refobjid::regclass::text END, d.refobjsubid, d.deptype "
        "FROM pg_depend d JOIN pg_rewrite r ON r.oid=d.objid "
        "WHERE d.classid='pg_rewrite'::regclass AND r.ev_class=to_regclass('rule_dep_view') "
        "AND d.refclassid IN ('pg_class'::regclass,'pg_proc'::regclass) ORDER BY 2,3,4,5"
    )
    expected = [["_RETURN", "pg_class", "rule_dep_input", "1", "n"],
                ["_RETURN", "pg_class", "rule_dep_input", "2", "n"],
                ["_RETURN", "pg_class", "rule_dep_sequence", "0", "n"],
                ["_RETURN", "pg_class", "rule_dep_view", "0", "i"],
                ["_RETURN", "pg_proc", "rule_dep_call(integer)", "0", "n"]]
    for peer in peers:
        peer.query("CREATE TABLE rule_dep_input(v int, w int)")
        peer.query("CREATE SEQUENCE rule_dep_sequence")
        peer.query("CREATE FUNCTION rule_dep_call(v int) RETURNS int LANGUAGE SQL RETURN v + 1")
        peer.query("CREATE VIEW rule_dep_view AS SELECT rule_dep_call(v) + rule_dep_call(w) AS k, "
                   "nextval('rule_dep_sequence') AS n FROM rule_dep_input")
        assert peer.query(dependency_sql) == expected
        peer.query("BEGIN")
        peer.query("DROP FUNCTION rule_dep_call(int) CASCADE")
        assert peer.query(dependency_sql) == []
        peer.query("ROLLBACK")
        assert peer.query(dependency_sql) == expected
        peer.query("DROP FUNCTION rule_dep_call(int) CASCADE")
        assert peer.query(dependency_sql) == []
        peer.query("DROP TABLE rule_dep_input")
        peer.query("DROP SEQUENCE rule_dep_sequence")


def verify_routine_backed_indexes(peers):
    execute = frame(b"E", bytes(5))
    dependency_sql = (
        "SELECT c.relname, p.proname, pg_get_function_identity_arguments(p.oid), "
        "d.objsubid, d.refobjsubid, d.deptype "
        "FROM pg_depend d JOIN pg_class c ON c.oid=d.objid JOIN pg_proc p ON p.oid=d.refobjid "
        "WHERE d.classid='pg_class'::regclass AND d.refclassid='pg_proc'::regclass "
        "AND c.relname IN ('routine_idx_expression','routine_idx_partial','routine_idx_repeat') "
        "ORDER BY c.relname"
    )
    expression_dependency = ["routine_idx_expression", "routine_idx_key", "v integer", "0", "0", "n"]
    partial_dependency = ["routine_idx_partial", "routine_idx_keep", "v integer", "0", "0", "n"]
    repeated_dependency = ["routine_idx_repeat", "routine_idx_key", "v integer", "0", "0", "n"]
    for peer in peers:
        peer.query("CREATE TABLE routine_idx_rows (v int NOT NULL)")
        peer.query("CREATE FUNCTION routine_idx_key(v int) RETURNS int LANGUAGE SQL IMMUTABLE RETURN v + 1")
        peer.query("CREATE FUNCTION routine_idx_key(v bigint) RETURNS bigint LANGUAGE SQL IMMUTABLE RETURN v + 1")
        peer.query("CREATE FUNCTION routine_idx_keep(v int) RETURNS bool LANGUAGE SQL IMMUTABLE RETURN v > 0")
        peer.query("CREATE FUNCTION routine_idx_stable(v int) RETURNS int LANGUAGE plpgsql STABLE "
                   "AS $$ BEGIN RETURN v; END $$")
        peer.query("INSERT INTO routine_idx_rows VALUES (-1), (1), (2)")
        peer.query("INSERT INTO routine_idx_rows SELECT v FROM generate_series(-800,-2) AS s(v)")
        peer.query("CREATE UNIQUE INDEX routine_idx_expression ON routine_idx_rows (routine_idx_key(v))")
        peer.query("CREATE INDEX routine_idx_partial ON routine_idx_rows (v) WHERE routine_idx_keep(v)")
        peer.query("CREATE INDEX routine_idx_repeat ON routine_idx_rows (routine_idx_key(v), routine_idx_key(v)) "
                   "WHERE routine_idx_key(v) > -800 AND routine_idx_key(v) < 800")
        assert peer.query(dependency_sql) == [expression_dependency, partial_dependency,
                                              repeated_dependency, repeated_dependency]
        peer.query("DROP INDEX routine_idx_repeat")
        peer.query("DROP FUNCTION routine_idx_key(bigint)")
        for sql, state in (
            ("CREATE INDEX routine_idx_bad ON routine_idx_rows (routine_idx_stable(v))", "42P17"),
            ("INSERT INTO routine_idx_rows VALUES (2)", "23505"),
            ("DROP FUNCTION routine_idx_key(int)", "2BP01"),
            ("DROP FUNCTION routine_idx_keep(int)", "2BP01"),
        ):
            result = cycle(peer, [parse(sql), bind(), execute])
            assert result == [(b"E", state)], (sql, result)
        peer.query("INSERT INTO routine_idx_rows VALUES (3)")
        peer.query("UPDATE routine_idx_rows SET v = 4 WHERE v = 3")
        assert peer.query("SELECT v FROM routine_idx_rows WHERE routine_idx_keep(v) ORDER BY v") == [
            ["1"], ["2"], ["4"],
        ]
        peer.query("ANALYZE routine_idx_rows")
        covered = "SELECT v FROM routine_idx_rows WHERE routine_idx_keep(v) ORDER BY v LIMIT 2"
        covered_plan = peer.query("EXPLAIN " + covered)
        assert any("routine_idx_partial" in line for [line] in covered_plan), covered_plan
        assert all("Filter" not in line for [line] in covered_plan), covered_plan
        assert peer.query(covered) == [["1"], ["2"]]
        assert peer.query("SELECT v FROM routine_idx_rows WHERE routine_idx_keep(v) AND v <> 1 "
                          "ORDER BY v LIMIT 2") == [["2"], ["4"]]
        uncovered = "SELECT v FROM routine_idx_rows WHERE v = -1"
        assert all("routine_idx_partial" not in line for [line] in peer.query("EXPLAIN " + uncovered))
        assert peer.query(uncovered) == [["-1"]]
        for predicate, index_name in (
            ("routine_idx_key(v) = 5", "routine_idx_expression"),
            ("routine_idx_keep(v) AND v = 4", "routine_idx_partial"),
        ):
            query = "SELECT v FROM routine_idx_rows WHERE " + predicate
            plan = peer.query("EXPLAIN " + query)
            assert any(index_name in line for [line] in plan), (index_name, plan)
            assert peer.query(query) == [["4"]]
        peer.query("BEGIN")
        peer.query("DROP FUNCTION routine_idx_key(int) CASCADE")
        assert peer.query("SELECT to_regclass('routine_idx_expression') IS NULL, "
                          "to_regclass('routine_idx_partial') IS NOT NULL") == [["t", "t"]]
        assert peer.query(dependency_sql) == [partial_dependency]
        peer.query("ROLLBACK")
        assert peer.query("SELECT to_regclass('routine_idx_expression') IS NOT NULL") == [["t"]]
        assert peer.query(dependency_sql) == [expression_dependency, partial_dependency]
        peer.query("ALTER FUNCTION routine_idx_key(int) RENAME TO routine_idx_renamed_key")
        peer.query("ALTER FUNCTION routine_idx_keep(int) RENAME TO routine_idx_renamed_keep")
        peer.query("CREATE FUNCTION routine_idx_key(v int) RETURNS int LANGUAGE SQL IMMUTABLE RETURN v + 1000")
        for predicate, index_name, used in (
            ("routine_idx_renamed_key(v) = 5", "routine_idx_expression", True),
            ("routine_idx_renamed_keep(v) AND v = 4", "routine_idx_partial", True),
            ("routine_idx_key(v) = 1004", "routine_idx_expression", False),
        ):
            query = "SELECT v FROM routine_idx_rows WHERE " + predicate
            plan = peer.query("EXPLAIN " + query)
            assert any(index_name in line for [line] in plan) == used, (predicate, plan)
            assert peer.query(query) == [["4"]]
        peer.query("DROP FUNCTION routine_idx_key(int)")
        peer.query("DROP FUNCTION routine_idx_renamed_key(int), routine_idx_renamed_keep(int) CASCADE")
        assert peer.query(dependency_sql) == []
        assert peer.query("SELECT to_regclass('routine_idx_expression') IS NULL, "
                          "to_regclass('routine_idx_partial') IS NULL") == [["t", "t"]]
        peer.query("DROP TABLE routine_idx_rows")
        peer.query("DROP FUNCTION routine_idx_stable(int)")


def verify_inlineable_routine_index_volatility(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE TABLE inline_idx_rows (v int NOT NULL)")
        peer.query("INSERT INTO inline_idx_rows SELECT v FROM generate_series(-800,4) AS s(v)")
        peer.query("CREATE FUNCTION inline_idx_key(v int) RETURNS int LANGUAGE SQL STABLE RETURN v + 1")
        peer.query("CREATE FUNCTION inline_idx_keep(v int) RETURNS bool LANGUAGE SQL VOLATILE RETURN v > 0")
        peer.query("CREATE FUNCTION inline_idx_read(v int) RETURNS int LANGUAGE SQL STABLE "
                   "BEGIN ATOMIC SELECT inline_idx_rows.v FROM inline_idx_rows LIMIT 1; END")
        peer.query("CREATE FUNCTION inline_idx_strict(v int) RETURNS int LANGUAGE SQL STABLE STRICT RETURN 7")
        peer.query("CREATE INDEX inline_idx_expression ON inline_idx_rows (inline_idx_key(v))")
        peer.query("CREATE INDEX inline_idx_partial ON inline_idx_rows (v) WHERE inline_idx_keep(v)")
        peer.query("ANALYZE inline_idx_rows")
        for predicate, index_name in (
            ("inline_idx_key(v) = 5", "inline_idx_expression"),
            ("inline_idx_keep(v) AND v = 4", "inline_idx_partial"),
        ):
            query = "SELECT v FROM inline_idx_rows WHERE " + predicate
            plan = peer.query("EXPLAIN " + query)
            assert any(index_name in line for [line] in plan), (index_name, plan)
            assert peer.query(query) == [["4"]]
        for call in ("inline_idx_read", "inline_idx_strict"):
            sql = f"CREATE INDEX inline_idx_bad ON inline_idx_rows ({call}(v))"
            result = cycle(peer, [parse(sql), bind(), execute], with_message=True)
            assert result == [(b"E", "42P17", "functions in index expression must be marked IMMUTABLE")], result
        peer.query("DROP FUNCTION inline_idx_read(int)")
        peer.query("DROP TABLE inline_idx_rows")
        peer.query("DROP FUNCTION inline_idx_key(int), inline_idx_keep(int), inline_idx_strict(int)")


def verify_routine_index_omits_unused_arguments(peers, volatility):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE TABLE unused_index_rows (v int NOT NULL)")
        peer.query("INSERT INTO unused_index_rows VALUES (1), (2)")
        peer.query("CREATE SEQUENCE unused_index_sequence")
        peer.query("CREATE FUNCTION unused_index_key(v int, ignored bigint DEFAULT nextval('unused_index_sequence')) "
                   f"RETURNS int LANGUAGE SQL {volatility} RETURN v + 1")
        peer.query("CREATE UNIQUE INDEX unused_index_ix ON unused_index_rows (unused_index_key(v))")
        peer.query("INSERT INTO unused_index_rows VALUES (3)")
        peer.query("UPDATE unused_index_rows SET v=4 WHERE v=3")
        peer.query("ALTER FUNCTION unused_index_key(int,bigint) RENAME TO unused_index_renamed")
        peer.query("INSERT INTO unused_index_rows VALUES (5)")
        result = cycle(peer, [parse("INSERT INTO unused_index_rows VALUES (4)"), bind(), execute])
        assert result == [(b"E", "23505")], result
        assert peer.query("SELECT v FROM unused_index_rows ORDER BY v") == [["1"], ["2"], ["4"], ["5"]]
        assert peer.query("SELECT nextval('unused_index_sequence')") == [["1"]]
        peer.query("DROP FUNCTION unused_index_renamed(int,bigint) CASCADE")
        assert peer.query("SELECT to_regclass('unused_index_ix') IS NULL") == [["t"]]
        peer.query("DROP TABLE unused_index_rows")
        peer.query("DROP SEQUENCE unused_index_sequence")


def verify_sql_standard_routine_index_cascade(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_inline_indexed (n int, keep int)")
        peer.query("INSERT INTO wire_inline_indexed VALUES (42,7)")
        peer.query("CREATE UNIQUE INDEX wire_inline_index_root ON wire_inline_indexed(n)")
        peer.query(
            "CREATE TABLE wire_inline_index_child (n int REFERENCES wire_inline_indexed(n), "
            "m int REFERENCES wire_inline_indexed(n))"
        )
        peer.query("INSERT INTO wire_inline_index_child VALUES (42,42)")
        peer.query(
            "CREATE FUNCTION wire_inline_index_reader() RETURNS bigint "
            "RETURN pg_relation_size('wire_inline_index_root'::regclass)"
        )
        peer.query("CREATE VIEW wire_inline_index_view AS SELECT wire_inline_index_reader() AS v")
        peer.query(
            "CREATE FUNCTION wire_inline_index_tail() RETURNS bigint "
            "BEGIN ATOMIC SELECT v FROM wire_inline_index_view; END"
        )
        for sql in ("DROP VIEW wire_inline_index_view",
                    "ALTER TABLE wire_inline_indexed DROP COLUMN n"):
            try:
                peer.query(sql)
            except WireError as error:
                assert error.sqlstate == "2BP01", error
            else:
                raise AssertionError(f"{sql} accepted despite a bound routine dependency")
        peer.query("BEGIN")
        peer.query("DROP VIEW wire_inline_index_view CASCADE")
        assert peer.query("SELECT to_regprocedure('wire_inline_index_tail()')") == [[None]]
        peer.query("ROLLBACK")
        assert peer.query(
            "SELECT to_regclass('wire_inline_index_view') IS NOT NULL, "
            "to_regprocedure('wire_inline_index_tail()') IS NOT NULL"
        ) == [["t", "t"]]
        peer.query("BEGIN")
        peer.query("ALTER TABLE wire_inline_indexed DROP COLUMN n CASCADE")
        peer.query("ROLLBACK")
        try:
            peer.query("INSERT INTO wire_inline_index_child VALUES (43,42)")
        except WireError as error:
            assert error.sqlstate == "23503", error
        else:
            raise AssertionError("rollback failed to restore the foreign key")
        peer.query("ALTER TABLE wire_inline_indexed DROP COLUMN n CASCADE")
        assert peer.query(
            "SELECT to_regclass('wire_inline_index_root'), to_regprocedure('wire_inline_index_reader()'), "
            "to_regclass('wire_inline_index_view'), to_regprocedure('wire_inline_index_tail()')"
        ) == [[None, None, None, None]]
        assert peer.query("SELECT keep FROM wire_inline_indexed") == [["7"]]
        peer.query("INSERT INTO wire_inline_index_child VALUES (43,43)")
        assert peer.query("SELECT n FROM wire_inline_index_child ORDER BY n") == [["42"], ["43"]]
        peer.query("DROP TABLE wire_inline_index_child")
        peer.query("DROP TABLE wire_inline_indexed")


def verify_sql_standard_routine_column_type(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_inline_types (n int, target int, spare int)")
        peer.query(
            "CREATE FUNCTION wire_inline_read() RETURNS int "
            "BEGIN ATOMIC SELECT n FROM wire_inline_types; END"
        )
        peer.query(
            "CREATE FUNCTION wire_inline_write(n int) RETURNS int BEGIN ATOMIC "
            "INSERT INTO wire_inline_types (target) VALUES (n) RETURNING target; END"
        )
        try:
            peer.query("ALTER TABLE wire_inline_types ALTER COLUMN spare TYPE bigint")
            for name in ("n", "target"):
                try:
                    peer.query(f"ALTER TABLE wire_inline_types ALTER COLUMN {name} TYPE bigint")
                except WireError as error:
                    assert error.sqlstate == "0A000", error
                    assert error.fields["M"] == "cannot alter type of a column used by a function or procedure"
                else:
                    raise AssertionError(f"ALTER COLUMN {name} changed a bound routine input")
            assert peer.query("SELECT wire_inline_write(5)") == [["5"]]
            assert peer.query("SELECT wire_inline_read()") == [[None]]
        finally:
            peer.query("DROP FUNCTION wire_inline_read()")
            peer.query("DROP FUNCTION wire_inline_write(int)")
            peer.query("DROP TABLE wire_inline_types")


def verify_network_btree_support(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT oprname, oprcom::oid, oprcode::oid, oprrest::oid, oprjoin::oid, p.prosupport::oid "
            "FROM pg_operator o JOIN pg_proc p ON p.oid = o.oprcode::oid "
            "WHERE o.oid IN (931,932,933,934,3552) ORDER BY o.oid"
        ) == [
            ["<<", "933", "927", "3560", "3561", "1173"],
            ["<<=", "934", "928", "3560", "3561", "1173"],
            [">>", "931", "929", "3560", "3561", "1173"],
            [">>=", "932", "930", "3560", "3561", "1173"],
            ["&&", "3552", "3551", "3560", "3561", "0"],
        ]
        assert peer.query(
            "SELECT '&&(inet,inet)'::regoperator::oid, "
            "network_sub(inet '10.0.0.1', '10/8'), network_subeq(inet '10/8', '10/8'), "
            "network_sup(inet '10/8', '10.0.0.1'), network_supeq(inet '10/8', '10/8'), "
            "network_overlap(inet '10/8', NULL)"
        ) == [["3552", "t", "t", "t", "t", None]]
        assert peer.query(
            "SELECT inet '10.0.0.1' << '10/8', '10.0.0.129/25' <<= '10.0.0.254/25', "
            "inet '10.0.0.1/25' && '10.0.0.128/25', inet '::/0' >>= '0.0.0.0/0', "
            "NULL::inet && '::1', 4 << 1, ARRAY[1] && ARRAY[1]"
        ) == [["t", "t", "f", "f", None, "8", "t"]]
        for sql, inputs in (
            ("SELECT $1 >> inet '10.0.0.5', inet '10.0.0.5' <<= $2", (b"10/8", b"10/8")),
            ("SELECT $1 >>= $2, $1 && $2", (b"::/0", b"::1")),
        ):
            assert cycle(peer, [parse(sql), frame(b"D", b"S\x00")],
                         parameter_description=True)[0] == (b"t", struct.pack("!HII", 2, 869, 869))
            assert cycle(peer, [bind(inputs, (0,), (1,)), execute]) == [
                (b"D", struct.pack("!HiBiB", 2, 1, 1, 1, 1))
            ]
        for expression, sqlstate in (
            ("$1 && $2", "42725"),
            ("'10/8' << '10/8'", "42725"),
            ("1 <<= 2", "42883"),
            ("inet '10/8' >> 1", "42883"),
            ("$1 << 1, $1 <<= '10/8'", "42883"),
            ("$1 <<= '10/8', $1 << 1", "42883"),
        ):
            assert cycle(peer, [parse(f"SELECT {expression}")]) == [(b"E", sqlstate)]
        assert cycle(peer, [parse("SELECT $1 <<= $1"), frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 869))
        assert cycle(peer, [bind((b"10/8",), (0,), (1,)), execute]) == [
            (b"D", struct.pack("!HiB", 1, 1, 1))
        ]
        assert peer.query(
            "SELECT inet '10/8' OPERATOR(pg_catalog.&&) inet '10.0.0.1'"
        ) == [["t"]]
        assert peer.query(
            "SELECT ~inet '192.0.2.129/25', inet '192.0.2.129/24' & '255.255.255.128/25', "
            "'::1/64' | inet '::2/127', inetnot(inet '::/0'), "
            "inetand(NULL, inet '10/8'), inetor(inet '::1/64', '::2/127')"
        ) == [["63.255.253.126/25", "192.0.2.128/25", "::3/127",
              "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff/0", None, "::3/127"]]
        assert peer.query(
            "SELECT oid, oprresult::oid, oprcode::oid "
            "FROM pg_operator WHERE oid IN (2634,2635,2636) ORDER BY oid"
        ) == [["2634", "869", "2627"], ["2635", "869", "2628"], ["2636", "869", "2629"]]
        assert cycle(peer, [parse("SELECT $1 & inet '255.255.255.128/25'"),
                            frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 869))
        masked = bytes((2, 25, 0, 4, 192, 0, 2, 128))
        assert cycle(peer, [bind((b"192.0.2.129/24",), (0,), (1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, len(masked)) + masked)
        ]
        for op in ("&", "|"):
            assert cycle(peer, [parse(f"SELECT inet '10/8' {op} inet '::1'"), bind(), execute]) == [
                (b"E", "22023")
            ]
        assert peer.query(
            "SELECT set_masklen('192.0.2.129', 0), set_masklen(inet '::1/64', -1), "
            "set_masklen(inet '::1', 127), set_masklen(NULL, 4), "
            "inet_same_family('192.0.2.129', '10/8'), "
            "inet_same_family('192.0.2.129', '::ffff:192.0.2.129'), "
            "inet_same_family('::1', NULL), "
            "'set_masklen(inet,integer)'::regprocedure::oid, "
            "'inet_same_family(inet,inet)'::regprocedure::oid"
        ) == [["192.0.2.129/0", "::1", "::1/127", None, "t", "f", None, "605", "4071"]]
        assert cycle(peer, [parse("SELECT set_masklen($1, $2)"), frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HII", 2, 869, 23))
        remasked = bytes((2, 25, 0, 4, 192, 0, 2, 129))
        assert cycle(peer, [bind((b"192.0.2.129", struct.pack("!i", 25)), (0, 1), (1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, len(remasked)) + remasked)
        ]
        for value, prefix in (("192.0.2.129", 33), ("::1", 129), ("::1", -2)):
            query = f"SELECT set_masklen(inet '{value}', {prefix})"
            assert cycle(peer, [parse(query), bind(), execute]) == [(b"E", "22023")]
        assert peer.query(
            "SELECT network_smaller('192.0.2.129/24', '192.0.2.1/25'), "
            "network_larger('192.0.2.129/24', '192.0.2.1/25'), "
            "network_larger('192.0.2.129', '::ffff:192.0.2.129'), "
            "network_smaller(NULL, '::1'), "
            "'network_larger(inet,inet)'::regprocedure::oid, "
            "'network_smaller(inet,inet)'::regprocedure::oid"
        ) == [["192.0.2.129/24", "192.0.2.1/25", "::ffff:192.0.2.129", None, "3562", "3563"]]
        assert cycle(peer, [parse("SELECT network_larger($1, $2), network_smaller($1, $2)"),
                            frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HII", 2, 869, 869))
        broader = bytes((2, 24, 0, 4, 192, 0, 2, 129))
        narrower = bytes((2, 25, 0, 4, 192, 0, 2, 1))
        assert cycle(peer, [bind((narrower, broader), (1, 1), (1,)), execute]) == [
            (b"D", struct.pack("!Hi", 2, len(narrower)) + narrower
             + struct.pack("!i", len(broader)) + broader)
        ]
        network_inputs = (
            "(VALUES (inet '192.0.2.0/25'), (inet '192.0.2.129/24'), "
            "(inet '192.0.2.1/25'), (inet '192.0.2.0/25'), (NULL)) AS v(ip)"
        )
        assert peer.query(
            "SELECT min(ip), max(ip), "
            "'min(inet)'::regprocedure::oid, 'max(inet)'::regprocedure::oid FROM " + network_inputs
        ) == [["192.0.2.129/24", "192.0.2.1/25", "3565", "3564"]]
        for condition in ("ip IS NULL", "false"):
            assert peer.query(
                "SELECT min(ip), max(ip) FROM " + network_inputs + " WHERE " + condition
            ) == [[None, None]]
        assert peer.query(
            "SELECT min(ip), max(ip) FROM " + network_inputs
            + " GROUP BY ip IS NULL ORDER BY ip IS NULL"
        ) == [["192.0.2.129/24", "192.0.2.1/25"], [None, None]]
        assert peer.query(
            "SELECT DISTINCT min(ip) OVER (), max(ip) OVER () FROM " + network_inputs
        ) == [["192.0.2.129/24", "192.0.2.1/25"]]
        assert peer.query(
            "SELECT abbrev('192.0.2.129'), text(inet '192.0.2.129'), "
            "abbrev('192.0.2.129/25'), abbrev('::ffff:0:1/120'), "
            "abbrev('::1'), abbrev(NULL::inet), 'abbrev(inet)'::regprocedure::oid"
        ) == [["192.0.2.129", "192.0.2.129/32", "192.0.2.129/25",
              "::ffff:0.0.0.1/120", "::1", None, "598"]]
        assert cycle(peer, [parse("SELECT abbrev($1)"), frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 869))
        abbreviated = b"192.0.2.129/25"
        assert cycle(peer, [bind((remasked,), (1,), (1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, len(abbreviated)) + abbreviated)
        ]
        assert peer.query(
            "SELECT 'inet_send(inet)'::regprocedure::oid, inet_send(NULL::inet)"
        ) == [["2497", None]]
        assert peer.query(
            "SELECT inet_in('192.0.2.129/25'), inet_out(inet '::ffff:0:1/120'), "
            "inet_in(NULL), inet_out(NULL), 'inet_in(cstring)'::regprocedure::oid, "
            "'inet_out(inet)'::regprocedure::oid"
        ) == [["192.0.2.129/25", "::ffff:0.0.0.1/120", None, None, "910", "911"]]
        assert cycle(peer, [parse("SELECT inet_out(inet_in($1))"), frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 2275))
        assert cycle(peer, [bind((b"192.0.2.129/25",), (0,), (0,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, len(abbreviated)) + abbreviated)
        ]
        assert cycle(peer, [bind((b"192.0.2.129/33",), (0,), (0,)), execute]) == [
            (b"E", "22P02")
        ]
        assert cycle(peer, [parse("SELECT $1::inet, inet_send($1)"), frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 869))
        for encoded in (remasked, bytes((3, 127, 0, 16)) + bytes(15) + b"\x01"):
            field = struct.pack("!i", len(encoded)) + encoded
            assert cycle(peer, [bind((encoded,), (1,), (1,)), execute]) == [
                (b"D", struct.pack("!H", 2) + field + field)
            ]
        assert peer.query(
            "SELECT inet '192.0.2.1/24' - '192.0.2.4/27', "
            "'192.0.2.4' - inet '192.0.2.1', inetmi('::', '::8000:0:0:0'), "
            "inetmi('::', 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff'), "
            "inetmi(NULL, '::1'), '-(inet,inet)'::regoperator::oid, "
            "'inetmi(inet,inet)'::regprocedure::oid"
        ) == [["-3", "3", "-9223372036854775808", "1", None, "2640", "2633"]]
        assert cycle(peer, [parse("SELECT inet '192.0.2.1' - $1"), frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 869))
        assert cycle(peer, [bind((b"192.0.2.4",), (0,), (1,)), execute]) == [
            (b"D", struct.pack("!Hiq", 1, 8, -3))
        ]
        for expression, sqlstate in (
            ("inet '::8000:0:0:0' - inet '::'", "22003"),
            ("inet '192.0.2.1' - inet '::1'", "22023"),
            ("inet '255.255.255.255' + 1", "22003"),
            ("inet '::' - 1", "22003"),
            ("inet '192.0.2.1' - '1'", "22P02"),
        ):
            assert cycle(peer, [parse(f"SELECT {expression}"), bind(), execute]) == [(b"E", sqlstate)]
        assert peer.query(
            "SELECT inet '192.0.2.255/25' + '1', 1::smallint + inet '192.0.2.1', "
            "inet '2001:db8::/64' - 1, inet '8000::' - '-9223372036854775808'::bigint, "
            "inetpl('::1', 1), int8pl_inet(1, '::1'), inetmi_int8('::1', 1), "
            "'+(inet,bigint)'::regoperator::oid, '+(bigint,inet)'::regoperator::oid, "
            "'-(inet,bigint)'::regoperator::oid"
        ) == [["192.0.3.0/25", "192.0.2.2", "2001:db7:ffff:ffff:ffff:ffff:ffff:ffff/64",
              "7fff:ffff:ffff:ffff:8000::", "::2", "::2", "::", "2637", "2638", "2639"]]
        assert cycle(peer, [parse("SELECT inet '192.0.2.128/25' + $1"),
                            frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 20))
        assert cycle(peer, [bind((struct.pack("!q", 1),), (1,), (1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, len(remasked)) + remasked)
        ]
        assert peer.query(
            # C returns memcmp's result for a whole-byte difference, whose
            # magnitude is unspecified.
            "SELECT network_cmp(inet '255.0.0.0', inet '0.0.0.0') > 0, "
            "network_cmp(inet '0.0.0.0/2', inet '192.0.0.0/3'), "
            "network_cmp(inet '10.0.0.1/8', inet '10.0.0.1/24'), "
            "network_cmp(inet '255.0.0.0', inet '::1'), "
            "network_eq(inet '10.0.0.1/8', inet '10.0.0.2/8'), "
            "network_lt(NULL, inet '::1')"
        ) == [["t", "-1", "-16", "-1", "f", None]]
        assert cycle(peer, [parse("SELECT network_cmp($1, inet '::1')"), frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 869))
        ipv4 = b"\x02\x20\x00\x04\xff\x00\x00\x00"
        assert cycle(peer, [bind((ipv4,), (1,), (1,)), execute]) == [(b"D", struct.pack("!Hii", 1, 4, -1))]
        assert peer.query("SELECT count(*) FROM pg_amop WHERE amopfamily=1974") == [["5"]]
        assert peer.query("SELECT count(*) FROM pg_amproc WHERE amprocfamily=1974") == [["3"]]
        assert peer.query("SELECT opfname FROM pg_opfamily WHERE oid=1974") == [["network_ops"]]
        assert peer.query(
            "SELECT pg_catalog.text(inet '::1'), pg_catalog.text('::1'), text('abc'), text(42), "
            "'pg_catalog.text(inet)'::regprocedure::oid"
        ) == [["::1/128", "::1", "abc", "42", "730"]]
        for oids, inferred, value, expected in (
            ((), 25, b"::1", b"::1"),
            ((869,), 869, ipv4, b"255.0.0.0/32"),
        ):
            query = "SELECT pg_catalog.text($1)"
            assert cycle(peer, [parse(query, oids), frame(b"D", b"S\x00")],
                         parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, inferred))
            data_rows = cycle(peer, [bind((value,), (1,), (1,)), execute], with_message=True)
            assert data_rows == [
                (b"D", struct.pack("!Hi", 1, len(expected)) + expected)
            ], (oids, data_rows)
        peer.query("CREATE FUNCTION public.text(x text) RETURNS text LANGUAGE SQL AS 'SELECT ''stored''::text'")
        try:
            assert peer.query(
                "SELECT text('abc'),text('abc'::text),text(inet '::1'),public.text('abc')"
            ) == [["abc", "stored", "::1/128", "stored"]]
            query = "SELECT text($1)"
            for oids, expected in (((), b"abc"), ((25,), b"stored")):
                assert cycle(peer, [parse(query, oids), frame(b"D", b"S\x00")],
                             parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 25))
                assert cycle(peer, [bind((b"abc",), (1,), (1,)), execute]) == [
                    (b"D", struct.pack("!Hi", 1, len(expected)) + expected)
                ]
        finally:
            peer.query("DROP FUNCTION public.text(text)")
        assert peer.query(
            "SELECT host(inet '::ffff:192.0.2.1/96'), "
            "masklen(inet '192.0.2.129/24'), family(inet '192.0.2.129/24'), family(NULL::inet), "
            "inet '::1'::text, inet '::1'"
        ) == [["::ffff:192.0.2.1", "24", "4", None, "::1/128", "::1"]]
        query = "SELECT family($1), masklen($1), host($1)"
        assert cycle(peer, [parse(query), frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 869))
        assert cycle(peer, [bind((ipv4,), (1,), (1,)), execute]) == [
            (b"D", struct.pack("!Hiiiii", 3, 4, 4, 4, 32, len(b"255.0.0.0")) + b"255.0.0.0")
        ]
        assert peer.query(
            "SELECT netmask(inet '192.0.2.129/25'), hostmask(inet '192.0.2.129/25'), "
            "broadcast(inet '192.0.2.129/25'), broadcast(inet '2001:db8::/127'), "
            "hostmask(inet '0.0.0.0/0'), netmask(inet '::1/128'), netmask(NULL::inet), "
            "'broadcast(inet)'::regprocedure::oid"
        ) == [["255.255.255.128", "0.0.0.127", "192.0.2.255/25", "2001:db8::1/127",
              "255.255.255.255", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", None, "698"]]
        assert cycle(peer, [parse("SELECT broadcast($1)"), frame(b"D", b"S\x00")],
                     parameter_description=True)[0] == (b"t", struct.pack("!HI", 1, 869))
        prefix25 = bytes((2, 25, 0, 4, 192, 0, 2, 129))
        broadcast = prefix25[:-1] + b"\xff"
        assert cycle(peer, [bind((prefix25,), (1,), (1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, 8) + broadcast)
        ]
        assert peer.query(
            "SELECT proname, proleakproof FROM pg_proc WHERE oid IN (926,5033) ORDER BY oid"
        ) == [["network_cmp", "t"], ["network_sortsupport", "f"]]
        peer.query("CREATE TABLE p13_inet_heap (id integer, address inet DEFAULT inet '127.0.0.1')")
        try:
            peer.query("INSERT INTO p13_inet_heap (id) VALUES (1)")
            assert peer.query("SELECT address FROM p13_inet_heap WHERE id = 1") == [["127.0.0.1"]]
            peer.query("INSERT INTO p13_inet_heap VALUES (2, '2001:db8::1/64'), (3, NULL)")
            assert cycle(peer, [parse("UPDATE p13_inet_heap SET address = $1 WHERE id = 1 RETURNING address"),
                                bind((ipv4,), (1,), (1,)), execute]) == [
                (b"D", struct.pack("!Hi", 1, len(ipv4)) + ipv4)
            ]
            assert peer.query("SELECT id, address FROM p13_inet_heap ORDER BY id") == [
                ["1", "255.0.0.0"], ["2", "2001:db8::1/64"], ["3", None],
            ]
            peer.query("CREATE UNIQUE INDEX p13_inet_heap_network_idx ON p13_inet_heap (address, id)")
            peer.query("INSERT INTO p13_inet_heap VALUES (7,'10.0.1.1/16'), (6,'10.0.2.1/8'), "
                       "(5,'10.0.1.1/8'), (4,'10.0.1.1/8')")
            assert peer.query(
                "SELECT address, id FROM p13_inet_heap WHERE address >= inet '10.0.0.0/8' "
                "AND address < inet '11.0.0.0/8' ORDER BY address, id"
            ) == [["10.0.1.1/8", "4"], ["10.0.1.1/8", "5"],
                  ["10.0.2.1/8", "6"], ["10.0.1.1/16", "7"]]
            assert cycle(peer, [parse("INSERT INTO p13_inet_heap VALUES (4,'10.0.1.1/8')"),
                                bind(), execute]) == [(b"E", "23505")]
            assert peer.query(
                "SELECT opc.opcname FROM pg_index i JOIN pg_opclass opc ON opc.oid=i.indclass[0] "
                "WHERE i.indexrelid='p13_inet_heap_network_idx'::regclass"
            ) == [["inet_ops"]]
        finally:
            peer.query("DROP TABLE p13_inet_heap")


def verify_inet_hashes(peers):
    execute = frame(b"E", bytes(5))
    expected_hashes = None
    expected_uuid = None
    for peer in peers:
        hashes = peer.query(
            "SELECT hashinet(v), hashinetextended(v, 0), hashinetextended(v, -1), "
            "hashinetextended(v, 4294967296) FROM (VALUES (1, inet '0.0.0.0/0'), "
            "(2, inet '192.0.2.129/24'), (3, inet '192.0.2.129/25'), (4, inet '::/0'), "
            "(5, inet '::ffff:192.0.2.129/120'), "
            "(6, inet '2001:db8:fedc:7654:3210:1234:89ab:cdef/127'), "
            "(7, NULL)) AS vals(ord, v) ORDER BY ord"
        )
        uuid = peer.query(
            "SELECT uuid_hash('00112233-4455-6677-8899-aabbccddeeff'), "
            "uuid_hash_extended('00112233-4455-6677-8899-aabbccddeeff', -1)"
        )
        if expected_hashes is None:
            # C's hash functions use native-endian word loads.
            assert len(hashes) == 7 and hashes[-1] == [None] * 4
            expected_hashes, expected_uuid = hashes, uuid
        assert hashes == expected_hashes, (hashes, expected_hashes)
        assert uuid == expected_uuid, (uuid, expected_uuid)
        assert peer.query(
            "SELECT 'hashinet(inet)'::regprocedure::oid, 'hashinetextended(inet,bigint)'::regprocedure::oid"
        ) == [["422", "779"]]
        assert cycle(peer, [parse("SELECT hashinet($1), hashinetextended($1, $2)"),
                            frame(b"D", b"S\x00")], parameter_description=True)[0] == (
            b"t", struct.pack("!HII", 2, 869, 20)
        )
        ipv4 = bytes((2, 24, 0, 4, 192, 0, 2, 129))
        hash32, _, hash64, _ = map(int, expected_hashes[1])
        assert cycle(peer, [bind((ipv4, struct.pack("!q", -1)), (1, 1), (1,)), execute]) == [
            (b"D", struct.pack("!Hiiiq", 2, 4, hash32, 8, hash64))
        ]
        assert cycle(peer, [bind((ipv4, None), (1, 1), (1,)), execute]) == [
            (b"D", struct.pack("!Hiii", 2, 4, hash32, -1))
        ]


def verify_stored_network_routines(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE FUNCTION p12_network_address(a inet DEFAULT inet '127.0.0.1') RETURNS inet LANGUAGE SQL "
                   "IMMUTABLE AS 'SELECT a'")
        peer.query("CREATE FUNCTION p12_network_routes(a inet[] DEFAULT '{::1}'::inet[]) RETURNS inet[] "
                   "LANGUAGE SQL IMMUTABLE AS 'SELECT a'")
        peer.query("""
            CREATE FUNCTION p12_network_pick(a inet[], i integer) RETURNS inet LANGUAGE plpgsql AS $$
            DECLARE picked inet;
            BEGIN
                picked := a[i];
                IF picked IS NULL THEN
                    RETURN inet '127.0.0.1';
                END IF;
                RETURN picked;
            END
            $$
        """)
        try:
            signature = peer.query(
                "SELECT pg_get_function_arguments('p12_network_routes(inet[])'::regprocedure), "
                "pg_get_function_result('p12_network_routes(inet[])'::regprocedure), p12_network_routes()"
            )
            assert signature == [["a inet[] DEFAULT '{::1}'::inet[]", "inet[]", "{::1}"]], signature
            assert peer.query(
                "SELECT pg_get_function_arguments('p12_network_address(inet)'::regprocedure), "
                "p12_network_address()"
            ) == [["a inet DEFAULT '127.0.0.1'::inet", "127.0.0.1"]]
            query = "SELECT p12_network_address($1)"
            assert cycle(peer, [parse(query), frame(b"D", b"S\x00")], parameter_description=True)[0] == (
                b"t", struct.pack("!HI", 1, 869)
            )
            ipv6 = bytes.fromhex("0340001020010db8000000000000000000000007")
            assert cycle(peer, [bind((ipv6,), (1,), (1,)), execute]) == [
                (b"D", struct.pack("!Hi", 1, len(ipv6)) + ipv6)
            ]
            query = "SELECT p12_network_pick($1,$2)"
            response = cycle(peer, [parse(query), frame(b"D", b"S\x00")], parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HII", 2, 1041, 23)), response
            routes = struct.pack("!iiIiii", 1, 1, 869, 2, -1, len(ipv6)) + ipv6 + struct.pack("!i", -1)
            loopback = bytes((2, 32, 0, 4, 127, 0, 0, 1))
            for subscript, expected in ((-1, ipv6), (0, loopback), (1, loopback)):
                assert cycle(peer, [bind((routes, struct.pack("!i", subscript)), (1,), (1,)), execute]) == [
                    (b"D", struct.pack("!Hi", 1, len(expected)) + expected)
                ]
        finally:
            peer.query("DROP FUNCTION p12_network_pick(inet[], integer)")
            peer.query("DROP FUNCTION p12_network_routes(inet[])")
            peer.query("DROP FUNCTION p12_network_address(inet)")


def verify_current_row_window_frames(peers):
    for peer in peers:
        source = "FROM (VALUES (1,1,1,10), (1,1,2,20), (1,2,3,30), (2,1,4,40)) AS s(p,k,id,v)"
        query = (
            "SELECT id, sum(v) OVER (PARTITION BY p ORDER BY id ROWS CURRENT ROW), "
            "sum(v) OVER w, rank() OVER w, count(*) OVER (PARTITION BY p RANGE CURRENT ROW) "
            f"{source} WINDOW w AS (PARTITION BY p ORDER BY k RANGE BETWEEN CURRENT ROW AND CURRENT ROW) "
            "ORDER BY id"
        )
        assert peer.query(query) == [
            ["1", "10", "30", "1", "3"], ["2", "20", "30", "1", "3"],
            ["3", "30", "30", "3", "3"], ["4", "40", "40", "1", "1"],
        ]
        assert cycle(peer, [parse("SELECT sum(1) OVER (ROWS UNBOUNDED FOLLOWING)")]) == [
            (b"E", "42P20")
        ]


def verify_datetime_btree_support(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT date_cmp(date '-infinity', date '0001-01-01 BC'), "
            "timestamp_cmp(timestamp '2000-01-01 00:00:00.000001', timestamp '2000-01-01'), "
            "timestamptz_cmp(timestamptz '2000-01-01 01:00+01', timestamptz '2000-01-01 00:00+00'), "
            "date_ne(date '2000-01-01', date '2000-01-02'), "
            "timestamp_lt(timestamp 'infinity', timestamp '-infinity'), "
            "timestamptz_ge(NULL, timestamptz 'infinity')"
        ) == [["-1", "1", "0", "t", "f", None]]
        assert peer.query(
            "SELECT date_cmp_timestamp(date '300000-01-01', timestamp 'infinity'), "
            "timestamp_cmp_date(timestamp '294000-01-01', date '300000-01-01'), "
            "date_cmp_timestamptz(date '-infinity', timestamptz '-infinity'), "
            "timestamptz_cmp_date(timestamptz 'infinity', date '300000-01-01'), "
            "date_ne_timestamp(date '2000-01-01', timestamp '2000-01-01 00:01'), "
            "timestamptz_ne_timestamp(NULL, timestamp '2000-01-01')"
        ) == [["-1", "-1", "0", "1", "t", None]]
        assert peer.query(
            "SELECT date '300000-01-01' < timestamp 'infinity', "
            "timestamp '294000-01-01' < date '300000-01-01', "
            "date '300000-01-01' IS DISTINCT FROM timestamp 'infinity', "
            "ROW(1, date '300000-01-01') < ROW(1, timestamp 'infinity'), "
            "ROW(1, date '2000-01-02') = ROW(1, timestamp '2000-01-01 00:00:00.000001'), "
            "NULL::date < timestamp 'infinity'"
        ) == [["t", "t", "t", "t", "f", None]]
        comparison = (
            "SELECT NULLIF($1, timestamp 'infinity'), "
            "CASE $1 WHEN timestamp 'infinity' THEN 1 ELSE 0 END"
        )
        assert cycle(peer, [parse(comparison, (1082,))]) == []
        for value, retained, branch in ((b"300000-01-01", b"300000-01-01", 0),
                                        (b"infinity", None, 1), (None, None, 0)):
            date_field = struct.pack("!i", -1) if retained is None else struct.pack("!i", len(retained)) + retained
            data_row = struct.pack("!H", 2) + date_field + struct.pack("!ii", 4, branch)
            assert cycle(peer, [bind((value,), results=(0, 1)), execute]) == [(b"D", data_row)]
        assert cycle(peer, [parse("SELECT $1 > $2", (1082, 1114)),
                            bind((struct.pack("!i", 1), struct.pack("!q", 2)), (1,), (1,)),
                            execute]) == [(b"D", struct.pack("!HiB", 1, 1, 1))]
        for types, expression, cases in (
            ((1082, 1115), "SELECT $1 < ANY ($2)", (
                ((b"300000-01-01", b"{294000-01-01,infinity}"), True),
                ((b"300000-01-01", b"{294000-01-01,NULL}"), None),
                ((None, b"{}"), False),
            )),
            ((1114, 1182), "SELECT $1 < ALL ($2)", (
                ((b"294000-01-01", b"{300000-01-01,infinity}"), True),
                ((b"294000-01-01", b"{2000-01-01,300000-01-01}"), False),
                ((None, b"{}"), True),
            )),
        ):
            assert cycle(peer, [parse(expression, types)]) == []
            for values, expected in cases:
                data = struct.pack("!Hi", 1, -1) if expected is None else struct.pack("!HiB", 1, 1, expected)
                assert cycle(peer, [bind(values, results=(1,)), execute]) == [(b"D", data)]
        for expression, expected in (
            ("$1 < ANY (VALUES ($2), (timestamp 'infinity'))", True),
            ("$1 < ALL (VALUES ($2), (timestamp 'infinity'))", False),
            ("$1 IN (VALUES ($2), (timestamp 'infinity'))", False),
            ("$1 NOT IN (VALUES ($2), (NULL::timestamp))", None),
            ("$1 < ALL (SELECT $2 WHERE false)", True),
            ("$1 IN ($2)", False),
            ("$1 NOT IN ($2)", True),
        ):
            data = struct.pack("!Hi", 1, -1) if expected is None else struct.pack("!HiB", 1, 1, expected)
            assert cycle(peer, [parse(f"SELECT {expression}", (1082, 1114)),
                                bind((b"300000-01-01", b"294000-01-01"), results=(1,)),
                                execute]) == [(b"D", data)]
        peer.query("CREATE TABLE p13_mixed_datetime (d date)")
        try:
            peer.query("CREATE INDEX p13_mixed_datetime_d_idx ON p13_mixed_datetime (d)")
            peer.query("INSERT INTO p13_mixed_datetime VALUES ('1999-12-31'), ('2000-01-01'), ('2000-01-02')")
            peer.query("INSERT INTO p13_mixed_datetime SELECT date '1900-01-01' + n FROM generate_series(1,4096) AS g(n)")
            peer.query("ANALYZE p13_mixed_datetime")
            query = "SELECT d FROM p13_mixed_datetime WHERE d >= timestamp '2000-01-01 00:00:00.000002'"
            plan = peer.query(f"EXPLAIN (COSTS OFF) {query}")
            assert any("p13_mixed_datetime_d_idx" in row[0] for row in plan), plan
            assert peer.query(query) == [["2000-01-02"]]
            statement = b"p13_mixed_datetime_bound"
            assert cycle(peer, [parse("SELECT d FROM p13_mixed_datetime WHERE d >= $1", (1114,), statement)]) == []
            try:
                for bound, expected in (
                    (2, [(b"D", struct.pack("!Hii", 1, 4, 1))]),
                    (86_400_000_001, []),
                    (None, []),
                ):
                    value = None if bound is None else struct.pack("!q", bound)
                    assert cycle(peer, [bind((value,), (1,), (1,), statement), execute]) == expected
            finally:
                assert cycle(peer, [frame(b"C", b"S" + statement + b"\x00")]) == []
            assert peer.query(
                "SELECT d FROM p13_mixed_datetime "
                "WHERE timestamp '1999-12-31 00:00:00.000001' > d AND d > timestamp '1999-12-30'"
            ) == [["1999-12-31"]]
        finally:
            peer.query("DROP TABLE p13_mixed_datetime")
        assert peer.query(
            "SELECT pg_typeof(d)::text, d::text FROM "
            "(VALUES (date '2000-01-02'), (date '300000-01-01')) l(d) JOIN "
            "(VALUES (timestamp '2000-01-02'), (timestamp 'infinity')) r(d) USING (d)"
        ) == [["timestamp without time zone", "2000-01-02 00:00:00"]]
        assert peer.query(
            "SELECT d::text FROM (VALUES (date '2000-01-02'), (date '2000-01-04')) l(d) "
            "FULL JOIN (VALUES (timestamp '2000-01-03'), (timestamp '2000-01-04')) r(d) USING (d) ORDER BY d"
        ) == [["2000-01-02 00:00:00"], ["2000-01-03 00:00:00"], ["2000-01-04 00:00:00"]]
        peer.query("CREATE TABLE p13_zoned_datetime (z timestamptz)")
        try:
            peer.query("CREATE INDEX p13_zoned_datetime_z_idx ON p13_zoned_datetime (z)")
            peer.query("INSERT INTO p13_zoned_datetime VALUES ('2024-03-10 04:00+00'), ('2024-03-10 07:30+00')")
            peer.query("INSERT INTO p13_zoned_datetime SELECT (date '1900-01-01' + n)::timestamptz "
                       "FROM generate_series(1,4096) AS g(n)")
            peer.query("ANALYZE p13_zoned_datetime")
            query = "SELECT z FROM p13_zoned_datetime WHERE z >= timestamp '2024-03-10 02:30'"
            plan = peer.query(f"EXPLAIN (COSTS OFF) {query}")
            assert any("p13_zoned_datetime_z_idx" in row[0] for row in plan), plan
            statement = b"p13_zoned_datetime_bound"
            assert cycle(peer, [parse("SELECT z FROM p13_zoned_datetime WHERE z >= $1 ORDER BY z",
                                      (1114,), statement)]) == []
            for zone, expected in (
                ("UTC", [b"2024-03-10 04:00:00+00", b"2024-03-10 07:30:00+00"]),
                ("America/New_York", [b"2024-03-10 03:30:00-04"]),
            ):
                peer.query(f"SET timezone TO '{zone}'")
                assert cycle(peer, [bind((b"2024-03-10 02:30",), statement=statement), execute]) == [
                    (b"D", struct.pack("!Hi", 1, len(value)) + value) for value in expected
                ]
            assert cycle(peer, [frame(b"C", b"S" + statement + b"\x00")]) == []
        finally:
            peer.query("RESET timezone")
            peer.query("DROP TABLE p13_zoned_datetime")
        peer.query("SET timezone TO 'America/New_York'")
        try:
            assert peer.query(
                "SELECT timestamp_cmp_timestamptz(timestamp '2024-03-10 02:30', "
                "timestamptz '2024-03-10 07:30+00'), "
                "timestamptz_cmp_timestamp(timestamptz '2024-11-03 05:30+00', "
                "timestamp '2024-11-03 01:30'), "
                "date_eq_timestamptz(date '2024-03-10', timestamptz '2024-03-10 05:00+00'), "
                "timestamp '2024-03-10 02:30' = timestamptz '2024-03-10 07:30+00', "
                "in_range(timestamptz '2024-03-10 16:30+00', timestamptz '2024-03-09 17:00+00', "
                "interval '1 day', false, true), "
                "in_range(timestamptz '2024-03-10 16:30+00', timestamptz '2024-03-09 17:00+00', "
                "interval '24 hours', false, true)"
            ) == [["0", "-1", "t", "t", "f", "t"]]
        finally:
            peer.query("RESET timezone")
        for type_oid, name, payload in ((1082, "date", struct.pack("!i", 1)),
                                        (1114, "timestamp", struct.pack("!q", 1)),
                                        (1184, "timestamptz", struct.pack("!q", 1))):
            epoch = "2000-01-01 00:00:00+00" if name == "timestamptz" else "2000-01-01"
            query = f"SELECT {name}_cmp($1, '{epoch}'::{name})"
            assert cycle(peer, [parse(query), frame(b"D", b"S\x00")], parameter_description=True)[0] == (
                b"t", struct.pack("!HI", 1, type_oid)
            )
            assert cycle(peer, [bind((payload,), (1,), (1,)), execute]) == [
                (b"D", struct.pack("!Hii", 1, 4, 1))
            ]
        assert peer.query(
            "SELECT count(*) FROM pg_amop WHERE amopfamily=434 AND amoplefttype=amoprighttype"
        ) == [["15"]]
        assert peer.query(
            "SELECT count(*) FROM pg_amproc WHERE amprocfamily=434 AND amproclefttype=amprocrighttype"
        ) == [["12"]]
        assert peer.query("SELECT count(*) FROM pg_amop WHERE amopfamily=434") == [["45"]]
        assert peer.query("SELECT count(*) FROM pg_amproc WHERE amprocfamily=434") == [["21"]]
        assert peer.query(
            "SELECT in_range(date '2024-02-29', date '2024-01-31', interval '1 month', false, true), "
            "in_range(timestamp '2024-02-28', timestamp '2024-03-31', interval '1 month', true, false), "
            "in_range(date '2000-01-01', date 'infinity', interval 'infinity', true, false), "
            "in_range(timestamp '2000-01-01', timestamp '-infinity', interval 'infinity', false, true), "
            "in_range(NULL::timestamp, timestamp '2000-01-01', interval '-1 day', false, true)"
        ) == [["t", "f", "t", "t", None]]
        for expression, sqlstate in (
            ("in_range(date '2000-01-01', date '2000-01-01', interval '-1 day', false, true)", "22013"),
            ("in_range(date '300000-01-01', date '2000-01-01', interval '-1 day', false, true)", "22008"),
            ("in_range(timestamp '2000-01-01', timestamp '294276-12-31 23:59:59.999999', "
             "interval '1 microsecond', false, true)", "22008"),
        ):
            assert cycle(peer, [parse(f"SELECT {expression}"), bind(), execute]) == [(b"E", sqlstate)]
        assert peer.query(
            "SELECT prosrc, provolatile FROM pg_proc WHERE oid BETWEEN 4133 AND 4135 ORDER BY oid"
        ) == [["in_range_date_interval", "i"], ["in_range_timestamp_interval", "i"],
              ["in_range_timestamptz_interval", "s"]]
        assert peer.query(
            "SELECT provolatile, proleakproof FROM pg_proc WHERE oid IN (2344,2357,2522,2526) ORDER BY oid"
        ) == [["i", "f"], ["s", "f"], ["s", "f"], ["s", "f"]]
        assert peer.query(
            "SELECT proname, prosrc, proleakproof FROM pg_proc WHERE oid IN (1092,1314,2045,6407,6409) ORDER BY oid"
        ) == [["date_cmp", "date_cmp", "t"], ["timestamptz_cmp", "timestamp_cmp", "t"],
              ["timestamp_cmp", "timestamp_cmp", "t"], ["date_skipsupport", "date_skipsupport", "f"],
              ["timestamp_skipsupport", "timestamp_skipsupport", "f"]]


def verify_interval_btree_support(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT interval_cmp(interval '1 month', interval '30 days'), "
            "interval_eq(interval '1 day', interval '24 hours'), "
            "in_range(interval '4 days', interval '1 day', interval '1 month -25 days', false, true), "
            "in_range(interval '4 days', interval '1 day', interval '1 month -25 days', false, false), "
            "in_range(interval '4 days', interval '8 days', interval '4 days', true, false), "
            "in_range(interval '4 days', interval '-infinity', interval 'infinity', false, false), "
            "in_range(interval '4 days', interval 'infinity', interval 'infinity', true, true), "
            "in_range(interval '4 days', interval '1 day', NULL::interval, false, true)"
        ) == [["0", "t", "t", "f", "t", "t", "t", None]]
        invalid = (
            "SELECT in_range(interval '1 day', interval '1 day', interval '1 month -31 days', false, true)"
        )
        assert cycle(peer, [parse(invalid), bind(), execute]) == [(b"E", "22013")]
        overflow = "SELECT in_range(interval '1 day', $1::interval, interval '1 month', false, true)"
        base = struct.pack("!qii", 0, 0, (1 << 31) - 1)
        assert cycle(peer, [parse(overflow), bind((base,), formats=(1,)), execute]) == [(b"E", "22008")]


def verify_native_signature_column_defaults(peers):
    for peer in peers:
        peer.query(
            "CREATE TABLE wire_native_defaults ("
            "strict_text text DEFAULT array_to_string(ARRAY[1, 2], NULL), "
            "non_strict_text text DEFAULT array_to_string(ARRAY[1, NULL, 3], ',', NULL))"
        )
        try:
            assert peer.query("INSERT INTO wire_native_defaults DEFAULT VALUES RETURNING *") == [
                [None, "1,3"]
            ]
        finally:
            peer.query("DROP TABLE wire_native_defaults")


def verify_bytea_aggregate_lengths(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_bytea_lengths(id integer, payload bytea)")
        try:
            peer.query("ALTER TABLE wire_bytea_lengths ALTER COLUMN payload SET STORAGE EXTERNAL")
            external_hex = "ab" * 5000
            peer.query(
                "INSERT INTO wire_bytea_lengths VALUES "
                rf"(1, '\xabcd'), (2, '\x{external_hex}'), (3, NULL)"
            )
            source = " FROM wire_bytea_lengths"
            assert peer.query("SELECT sum(id)" + source) == [["6"]]
            assert peer.query("SELECT sum(length(payload))" + source) == [["5002"]]
            assert peer.query("SELECT sum(octet_length(payload)), count(payload)" + source) == [
                ["5002", "2"]
            ]
            assert peer.query("SELECT sum(length(payload))" + source + " WHERE id >= 2") == [
                ["5000"]
            ]
            assert peer.query("SELECT sum(length(payload))" + source + " WHERE id = 3") == [
                [None]
            ]
            assert peer.query(
                "SELECT id, sum(length(payload))" + source + " GROUP BY id ORDER BY id"
            ) == [["1", "2"], ["2", "5000"], ["3", None]]
            assert peer.query(
                "SELECT sum(length(payload) ORDER BY id DESC)" + source + " WHERE id <= 2"
            ) == [["5002"]]
            assert peer.query(
                "SELECT length(payload), substring(payload, 1, 1)" + source + " WHERE id = 1"
            ) == [["2", r"\xab"]]
            peer.query("ALTER TABLE wire_bytea_lengths ALTER COLUMN payload SET STORAGE MAIN")
            peer.query(
                "INSERT INTO wire_bytea_lengths VALUES "
                rf"(4, '\x'), (5, '\x{external_hex}')"
            )
            assert peer.query(
                "SELECT sum(octet_length(payload)), count(octet_length(payload))"
                + source + " WHERE id >= 3"
            ) == [["5000", "2"]]
            for label_type in ("text", "varchar(127)"):
                peer.query(
                    f"ALTER TABLE wire_bytea_lengths ADD COLUMN label {label_type} DEFAULT 'é'"
                )
                peer.query("UPDATE wire_bytea_lengths SET label = 'øø' WHERE id = 5")
                assert peer.query("SELECT sum(id)" + source) == [["15"]]
                assert peer.query("SELECT sum(octet_length(label))" + source) == [["12"]]
                assert peer.query("SELECT sum(length(label))" + source) == [["6"]]
                assert peer.query(
                    "SELECT sum(octet_length(label)), sum(length(label))" + source
                ) == [["12", "6"]]
                peer.query("ALTER TABLE wire_bytea_lengths DROP COLUMN label")
        finally:
            peer.query("DROP TABLE wire_bytea_lengths")


def verify_fetch_with_ties(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT (SELECT 10 UNION ALL SELECT 20 ORDER BY 1 FETCH FIRST rows ROWS ONLY) "
            "FROM (VALUES (1)) AS v(rows)"
        ) == [["10"]]
        assert peer.query(
            "SELECT k FROM (VALUES (2), (1), (1), (3)) AS r(k) "
            "ORDER BY k OFFSET 1 FETCH NEXT 1 ROW WITH TIES"
        ) == [["1"]]
        assert peer.query(
            "SELECT k FROM (VALUES (2), (1), (1), (3)) AS r(k) "
            "ORDER BY k FETCH FIRST ROW WITH TIES"
        ) == [["1"], ["1"]]
        assert peer.query(
            "VALUES (2), (1), (1) ORDER BY 1 FETCH FIRST ROW WITH TIES"
        ) == [["1"], ["1"]]
        ordered_values = "VALUES (1), (1), (1), (2) ORDER BY 1 FETCH FIRST ROW WITH TIES"
        assert peer.query(ordered_values + " OFFSET 1") == [["1"], ["1"]]
        assert peer.query(f"({ordered_values}) OFFSET 1") == [["1"]]
        assert peer.query(
            "SELECT 2 UNION ALL SELECT 1 UNION ALL SELECT 1 ORDER BY 1 FETCH FIRST ROW WITH TIES"
        ) == [["1"], ["1"]]
        assert peer.query(
            "SELECT k FROM (VALUES (7)) AS seed(k) UNION ALL "
            "(SELECT k FROM (VALUES (2), (1), (1)) AS ties(k) "
            "ORDER BY k FETCH FIRST ROW WITH TIES) ORDER BY 1"
        ) == [["1"], ["1"], ["7"]]
        assert peer.query(
            "SELECT k FROM (VALUES (1), (NULL::integer), (NULL::integer)) AS r(k) "
            "ORDER BY k NULLS FIRST FETCH FIRST ROW WITH TIES"
        ) == [[None], [None]]
        expanded = peer.query(
            "SELECT generate_series(1, 2) FROM (VALUES (2), (1), (1)) AS r(k) "
            "ORDER BY k FETCH FIRST ROW WITH TIES"
        )
        assert sorted(expanded) == [["1"], ["1"], ["2"], ["2"]], expanded
        collated = peer.query(
            "SELECT generate_series(1, 2) FROM (VALUES ('b'), ('a'), ('a')) AS r(k) "
            'ORDER BY k COLLATE "C" FETCH FIRST ROW WITH TIES'
        )
        assert sorted(collated) == [["1"], ["1"], ["2"], ["2"]], collated
        assert peer.query(
            "SELECT generate_series(1, k) AS n FROM (VALUES (3), (2)) AS r(k) "
            "ORDER BY n DESC OFFSET 1 FETCH FIRST ROW WITH TIES"
        ) == [["2"], ["2"]]
        peer.query("CREATE SEQUENCE wire_tie_key")
        try:
            volatile_key = ("SELECT 0 FROM generate_series(1, 8) "
                            "ORDER BY (nextval('wire_tie_key') + 1) / 2 FETCH FIRST {} ROWS WITH TIES")
            assert peer.query(volatile_key.format(1)) == [["0"], ["0"]]
            assert peer.query(volatile_key.format(0)) == []
            assert peer.query("SELECT currval('wire_tie_key')") == [["8"]]
        finally:
            peer.query("DROP SEQUENCE wire_tie_key")
        for source, rows in (
            ("SELECT k FROM (VALUES (2), (1), (1)) AS r(k) ORDER BY k FETCH FIRST ROW WITH TIES",
             [["1"], ["1"]]),
            ("SELECT 2 AS n UNION ALL SELECT 1 UNION ALL SELECT 1 "
             "ORDER BY 1 FETCH FIRST (SELECT 1) ROW WITH TIES", [["1"], ["1"]]),
            ("SELECT 1 AS n ORDER BY 1 FETCH FIRST (SELECT 1) ROW WITH TIES", [["1"]]),
            ("SELECT n, (SELECT 10 UNION ALL SELECT 20 ORDER BY 1 "
             "FETCH FIRST r.n ROWS WITH TIES) AS value "
             "FROM (VALUES (0), (1)) AS r(n) ORDER BY n", [["0", None], ["1", "10"]]),
        ):
            peer.query("CREATE VIEW wire_with_ties AS " + source)
            try:
                assert peer.query("SELECT * FROM wire_with_ties") == rows
                definition = peer.query("SELECT pg_get_viewdef('wire_with_ties'::regclass, true)")[0][0]
                assert "WITH TIES" in definition.upper(), definition
                assert peer.query(definition) == rows, definition
            finally:
                peer.query("DROP VIEW wire_with_ties")
        for count, values in ((b"1", (b"1", b"1")), (b"0", ()),
                              (None, (b"1", b"1", b"2"))):
            query = "VALUES (2), (1), (1) ORDER BY 1 FETCH FIRST $1 ROWS WITH TIES"
            response = cycle(peer, [parse(query), bind((count,)), execute])
            assert response == [(b"D", struct.pack("!Hi1s", 1, 1, value)) for value in values]
        assert cycle(peer, [parse("SELECT 1 FETCH FIRST ROW WITH TIES")]) == [(b"E", "42601")]
        assert cycle(peer, [
            parse("SELECT 1 ORDER BY 1 FETCH FIRST NULL ROW WITH TIES")
        ]) == [(b"E", "2201W")]
        assert cycle(peer, [
            parse("SELECT nonexistent ORDER BY 1 FETCH FIRST NULL ROW WITH TIES")
        ]) == [(b"E", "42703")]


def verify_offset_parameter_inference(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, inputs, rows in (
            ("VALUES (1), (2), (3) OFFSET $1", (b"1",), (b"2", b"3")),
            ("VALUES (1), (2), (3) OFFSET $1", (None,), (b"1", b"2", b"3")),
            ("VALUES (1), (2), (3) LIMIT ALL OFFSET $1", (b"1",), (b"2", b"3")),
            ("VALUES (1), (2), (3) LIMIT NULL OFFSET ($1)", (b"1",), (b"2", b"3")),
            ("SELECT 1 UNION ALL SELECT 2 OFFSET $1", (b"2",), ()),
            ("SELECT n FROM (VALUES (3), (1), (2)) AS r(n) ORDER BY n LIMIT $1 OFFSET $2",
             (b"1", b"1"), (b"2",)),
            ("SELECT n FROM (VALUES (3), (1), (2)) AS r(n) ORDER BY n OFFSET $2 ROWS LIMIT $1",
             (b"1", b"1"), (b"2",)),
            ("SELECT n FROM (VALUES (3), (1), (2)) AS r(n) ORDER BY n OFFSET $2 ROWS FETCH NEXT $1 ROWS ONLY",
             (b"1", b"1"), (b"2",)),
        ):
            response = cycle(peer, [parse(sql), describe, bind(inputs), execute],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!H", len(inputs)) + struct.pack("!I", 20) * len(inputs))
            assert [body for kind, body in response if kind == b"D"] == [
                struct.pack("!Hi1s", 1, 1, row) for row in rows
            ], (sql, response)
        assert cycle(peer, [parse("SELECT 1 OFFSET $1"), bind((b"-1",)), execute]) == [(b"E", "2201X")]
        assert cycle(peer, [parse("SELECT $1 OFFSET $1")]) == [(b"E", "42P08")]
        assert cycle(peer, [parse("VALUES (1), (2) OFFSET 0 + 1 ROWS")]) == [(b"E", "42601")]
        assert cycle(peer, [parse("VALUES (1), (2) OFFSET $1::bigint ROWS")]) == [(b"E", "42601")]
        assert peer.query("VALUES (1), (2) OFFSET (0 + 1) ROWS") == [["2"]]
        assert peer.query("VALUES (1), (2) OFFSET +1 ROW") == [["2"]]
        assert peer.query("SELECT 1 WHERE EXISTS (SELECT 1 OFFSET 1)") == []
        assert peer.query(
            "VALUES (1), (2) LIMIT '1' OFFSET (SELECT 1 FROM pg_class WHERE oid = 1259)"
        ) == [["2"]]


def verify_boolean_parameter_inference(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, value in (
            ("SELECT 7 WHERE $1", b"7"),
            ("SELECT 7 WHERE true AND $1", b"7"),
            ("SELECT 7 HAVING $1", b"7"),
            ("SELECT $1::boolean WHERE $1", b"t"),
        ):
            response = cycle(peer, [parse(sql), describe, bind((b"true",)), execute],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HI", 1, 16)), (sql, response)
            assert response[-1] == (b"D", struct.pack("!Hi", 1, len(value)) + value), (sql, response)
        for sql, state in (
            ("SELECT $1 WHERE $1", "42P08"),
            ("SELECT $1 HAVING $1", "42P08"),
            ("SELECT $1::integer WHERE $1", "42804"),
        ):
            assert cycle(peer, [parse(sql)]) == [(b"E", state)], sql


def verify_json_predicate(peers):
    statement = b"json_predicate"
    describe = frame(b"D", b"S" + statement + b"\0")
    execute = frame(b"E", bytes(5))
    predicate_sql = "SELECT $1 IS JSON, $1 IS JSON OBJECT WITH UNIQUE KEYS, $1 IS NOT JSON ARRAY"
    true = struct.pack("!iB", 1, 1)
    false = struct.pack("!iB", 1, 0)
    null = struct.pack("!i", -1)
    for peer in peers:
        for oids in ((), (0,), (705,)):
            response = cycle(peer, [parse(predicate_sql, oids, statement), describe],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HI", 1, 25)), response
            for value, expected in (
                (b'{"k":{"k":2}}', true + true + true),
                (br'{"k":1,"\u006b":2}', true + false + true),
                (b'{"a":[{"k":1,"k":2}]}', true + false + true),
                (b'{"k":1e999999}', true + true + true),
                (b'[]', true + false + false),
                (b'{broken', false + false + true),
                (None, null * 3),
            ):
                for formats in ((), (1,)):
                    result = cycle(peer, [bind((value,), formats, (1,), statement), execute])
                    assert result == [(b"D", struct.pack("!H", 3) + expected)], (value, result)
            cycle(peer, [frame(b"C", b"S" + statement + b"\0")])
        assert cycle(peer, [parse("SELECT 1 IS JSON")]) == [(b"E", "42804")]
        for sql, expected in (
            ("SELECT 'null'::jsonb IS JSON SCALAR", true),
            ("SELECT '[]'::jsonb IS JSON ARRAY", true),
            ("SELECT '{\"k\":1,\"k\":2}'::jsonb IS JSON WITH UNIQUE", true),
            ("SELECT '{\"k\":1,\"k\":2}'::json IS JSON WITH UNIQUE", false),
            ("SELECT '{\"k\":1,\"k\":2}' IS JSON WITHOUT UNIQUE", true),
            ("SELECT '\\x5b5d'::bytea IS JSON ARRAY", true),
        ):
            assert cycle(peer, [parse(sql), bind(results=(1,)), execute]) == [
                (b"D", struct.pack("!H", 1) + expected)
            ], sql
        assert cycle(peer, [parse("SELECT '\\xff'::bytea IS JSON"), bind(), execute]) == [
            (b"E", "22021")
        ]


def verify_comparison_parameter_inference(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for sql, inputs, oids in (
            ("SELECT 7 WHERE $1 = 2", (b"2",), (23,)),
            ("SELECT 7 WHERE $1 = inet '192.0.2.129/24'", (b"192.0.2.129/24",), (869,)),
            ("SELECT 7 WHERE inet '192.0.2.250/25' < $1", (b"192.0.2.128/26",), (869,)),
            ("SELECT 7 WHERE $1 < inet '192.0.2.129/25'", (b"192.0.2.128/25",), (869,)),
            ("SELECT 7 WHERE $1 < inet '192.0.2.1/26'", (b"192.0.2.1/25",), (869,)),
            ("SELECT 7 WHERE $1 > inet '192.0.2.1/26'", (b"192.0.2.128/25",), (869,)),
            ("SELECT 7 WHERE $1 < inet '::/0'", (b"255.255.255.255",), (869,)),
            ("SELECT 7 WHERE $1 IS NOT DISTINCT FROM NULL::inet", (None,), (869,)),
            ("SELECT 7 WHERE inet '192.0.2.129/24' = '192.0.2.129/24'", (), ()),
            ("SELECT 7 WHERE $1 IN (inet '192.0.2.1', inet '::1')", (b"::1",), (869,)),
            ("SELECT 7 FROM (VALUES (7, inet '192.0.2.250/25'), (8, inet '192.0.2.128/26')) "
             "AS addresses(id, addr) ORDER BY addr LIMIT 1", (), ()),
            ("SELECT 7 WHERE $1 IS DISTINCT FROM 2::bigint", (None,), (20,)),
            ("SELECT 7 WHERE $1 IS NOT DISTINCT FROM $2", (b"same", b"same"), (25, 25)),
            ("SELECT 7 WHERE $1 IS NOT DISTINCT FROM NULL::integer", (None,), (23,)),
            ("SELECT 7 WHERE ROW($1, $2) IS DISTINCT FROM ROW(1::bigint, 'x'::text)",
             (b"1", None), (20, 25)),
            ("SELECT 7 WHERE ($1, $2) IS NOT DISTINCT FROM (1::bigint, NULL::text)",
             (b"1", None), (20, 25)),
            ("SELECT 7 WHERE ROW() IS NOT DISTINCT FROM ROW()", (), ()),
            ("SELECT 7 WHERE ROW(ROW($1::bigint, NULL::text)) "
             "IS NOT DISTINCT FROM ROW(ROW(1::bigint, NULL::text))", (b"1",), (20,)),
            ("SELECT 7 WHERE ROW(NULL, 1) IS DISTINCT FROM NULL", (), ()),
            ("SELECT 7 WHERE ROW($1, 2) = ROW(1::bigint, 2)", (b"1",), (20,)),
            ("SELECT 7 WHERE ROW($1, NULL) < ROW(2::bigint, NULL)", (b"1",), (20,)),
            ("SELECT 7 WHERE (ROW($1, NULL) < ROW(1::bigint, 2)) IS UNKNOWN", (b"1",), (20,)),
            ("SELECT 7 WHERE ROW($1, 2) >= ROW(1::bigint, 2)", (b"1",), (20,)),
            ("SELECT 7 FROM (VALUES (1::bigint, 'x'::text)) AS q(a,b) "
             "WHERE ROW(q.*) IS NOT DISTINCT FROM ROW($1, $2)", (b"1", b"x"), (20, 25)),
            ("SELECT 7 WHERE ROW($1, NULL) <> ROW(1::bigint, NULL)", (b"2",), (20,)),
            ("SELECT 7 WHERE (ROW($1, NULL) = ROW(1::bigint, NULL)) IS UNKNOWN", (b"1",), (20,)),
            ("SELECT 7 WHERE 2::bigint = $1", (b"2",), (20,)),
            ("SELECT 7 WHERE $1 = true", (b"true",), (16,)),
            ("SELECT 7 WHERE $1 LIKE $2", ("éx".encode(), b"_x"), (25, 25)),
            ("SELECT 7 WHERE 'a' NOT LIKE $1", (b"_\\",), (25,)),
            ("SELECT 7 WHERE $1 SIMILAR TO $2", (b"abbbc", b"(ab+|z)c"), (25, 25)),
            ("SELECT 7 WHERE $1 NOT SIMILAR TO 'b+'", (b"abb",), (25,)),
            ("SELECT 7 WHERE $1 SIMILAR TO $2 ESCAPE $3", (b"a%", b"a!%", b"!"), (25, 25, 25)),
            ("SELECT 7 WHERE ($1 SIMILAR TO 'abc' ESCAPE NULL) IS UNKNOWN", (b"abc",), (25,)),
            ("SELECT 7 WHERE $1 LIKE ANY ($2)", (b"abc", b"{z%,a%}"), (25, 1009)),
            ("SELECT 7 WHERE $1 = ANY ('1 2'::oidvector)", (b"2",), (26,)),
            ("SELECT 7 WHERE $1 <> ALL ('1 2'::oidvector)", (b"3",), (26,)),
            ("SELECT 7 WHERE $1 NOT ILIKE ALL (ARRAY['x%'::text, 'y%'])", (b"abc",), (25,)),
            ("SELECT 7 WHERE ($1 LIKE ALL (ARRAY['a%'::text, NULL])) IS UNKNOWN", (b"abc",), (25,)),
            ("SELECT 7 WHERE ($1 LIKE ANY (ARRAY[]::text[])) IS FALSE", (None,), (25,)),
            ("SELECT 7 WHERE $1 LIKE SOME (SELECT 'a%'::text)", (b"abc",), (25,)),
            ("SELECT 7 WHERE $1 LIKE ANY (ARRAY['a%'::bytea])", (b"abc",), (17,)),
            ("SELECT 7 WHERE $1 OPERATOR(pg_catalog.~~) ANY (ARRAY['a%'::text])", (b"abc",), (25,)),
            ("SELECT 7 WHERE $1 LIKE $2 ESCAPE $3", (b"a%", b"a!%", b"!"), (25, 25, 25)),
            ("SELECT 7 WHERE $1 ILIKE 'aé%' ESCAPE 'é'", (b"A%",), (25,)),
            ("SELECT 7 WHERE $1 LIKE $2 ESCAPE ''", (b"a\\tail", b"a\\%"), (25, 25)),
            ("SELECT 7 WHERE ($1 LIKE 'abc' ESCAPE NULL) IS UNKNOWN", (b"abc",), (25,)),
            ("SELECT 7 WHERE $1 LIKE 'a!%'::bytea ESCAPE $2", (b"a%", b"!"), (17, 17)),
            ("SELECT 7 WHERE 'A'::varchar ILIKE $1", (b"a",), (25,)),
            ("SELECT 7 WHERE $1 NOT ILIKE 'other%'", (b"another",), (25,)),
            ("SELECT 7 WHERE ($1 NOT LIKE '%') IS UNKNOWN", (None,), (25,)),
            ("SELECT 7 WHERE $1 LIKE 'a%'::bytea", (b"abc",), (17,)),
            ("SELECT 7 WHERE $1 OPERATOR(pg_catalog.~~) $2", (b"a%", b"a\\%"), (25, 25)),
            ("SELECT 7 WHERE true = NOT $1", (b"false",), (16,)),
            ("SELECT 7 WHERE false IS DISTINCT FROM NOT $1", (b"false",), (16,)),
            ("SELECT 7 WHERE $1 IS TRUE", (b"true",), (16,)),
            ("SELECT 7 WHERE $1::integer ISNULL", (None,), (23,)),
            ("SELECT 7 WHERE $1::bigint NOTNULL", (b"0",), (20,)),
            ("SELECT 7 FROM (VALUES (1)) AS a(x) JOIN (VALUES (2)) AS b(y) ON $1",
             (b"true",), (16,)),
            ("SELECT 7 FROM (VALUES (1)) AS a(x) LEFT JOIN (VALUES (2)) AS b(y) ON $1 WHERE b.y IS NULL",
             (None,), (16,)),
            ("SELECT 7 WHERE $1 IS FALSE", (b"false",), (16,)),
            ("SELECT 7 WHERE $1 IS NOT TRUE", (None,), (16,)),
            ("SELECT 7 WHERE $1 IS NOT FALSE", (None,), (16,)),
            ("SELECT 7 WHERE $1 IS UNKNOWN", (None,), (16,)),
            ("SELECT 7 WHERE $1 IS NOT UNKNOWN", (b"false",), (16,)),
            ("SELECT 7 WHERE NOT ($1 IS UNKNOWN)", (b"true",), (16,)),
            ("SELECT 7 WHERE $1 = 'word'::varchar", (b"word",), (25,)),
            ("SELECT 7 WHERE $1 = DATE '2003-01-02'", (b"2003-01-02",), (1082,)),
            ("SELECT 7 WHERE $1 = ARRAY[1, 2]", (b"{1,2}",), (1007,)),
            ("SELECT 7 WHERE ARRAY['a'::text] < $1", (b"{b}",), (1009,)),
            ("SELECT 7 WHERE $1 = '{}'::jsonb", (b"{}",), (3802,)),
            ("SELECT 7 WHERE $1 @> ARRAY[2]", (b"{1,2}",), (1007,)),
            ("SELECT 7 WHERE ARRAY[2] && $1", (b"{1,2}",), (1007,)),
            ("SELECT 7 WHERE $1 <@ ARRAY['a'::text, 'b']", (b"{b}",), (1009,)),
            ("SELECT 7 WHERE '{}'::jsonb <@ $1", (b"{}",), (3802,)),
            ("SELECT 7 WHERE $1 ? $2", (b'{"a":1}', b"a"), (3802, 25)),
            ("SELECT 7 WHERE '{\"a\":1}'::jsonb ?| $1", (b"{b,a}",), (1009,)),
            ("SELECT 7 WHERE $1 ?& ARRAY['a'::text]", (b'{"a":1}',), (3802,)),
            ("SELECT 7 WHERE '{\"a\":{\"b\":1}}'::json #>> $1 = '1'", (b"{a,b}",), (1009,)),
            ("SELECT 7 WHERE '{\"a\":{\"b\":1}}'::jsonb #> $1 = '1'::jsonb", (b"{a,b}",), (1009,)),
            ("SELECT 7 WHERE $1 #- $2 = '{}'::jsonb", (b'{"a":1}', b"{a}"), (3802, 1009)),
            ("SELECT 7 WHERE ('{\"0\":1}'::jsonb - $1) = '{}'::jsonb", (b"0",), (25,)),
            ("SELECT 7 WHERE ($1 - 'a'::varchar) = '{}'::jsonb", (b'{"a":1}',), (3802,)),
            ("SELECT 7 WHERE ($1 - ARRAY['a'::text]) = '{}'::jsonb", (b'{"a":1}',), (3802,)),
            ("SELECT 7 WHERE '{\"0\":1}'::json ->> $1 = '1'", (b"0",), (25,)),
            ("SELECT 7 WHERE '{\"0\":1}'::jsonb -> $1 = '1'::jsonb", (b"0",), (25,)),
            ("SELECT 7 WHERE $1 = $2", (b"word", b"word"), (25, 25)),
            ("SELECT 7 WHERE $1 IN (7::bigint)", (b"7",), (20,)),
            ("SELECT 7 WHERE 7::smallint NOT IN ($1)", (b"8",), (21,)),
            ("SELECT 7 WHERE $1 IN ($2)", (b"word", b"word"), (25, 25)),
            ("SELECT 7 WHERE $1 IN (2, 7::bigint)", (b"7",), (20,)),
            ("SELECT 7 WHERE $1 IN (2, 7.5::numeric)", (b"7.5",), (1700,)),
            ("SELECT 7 WHERE $1 IN (2, 7.5::real)", (b"7.5",), (700,)),
            ("SELECT 7 FROM (VALUES (6)) AS t(x) WHERE $1 IN (t.x, 1::numeric, 2::numeric)",
             (b"6",), (1700,)),
            ("SELECT 7 WHERE 7::smallint IN ($1, 8::bigint, $2)", (b"7", None), (20, 20)),
            ("SELECT 7 WHERE $1 NOT IN ($2, $3)", (b"a", b"b", b"c"), (25, 25, 25)),
            ("SELECT 7 WHERE $1 = ANY(ARRAY[7::bigint])", (b"7",), (20,)),
            ("SELECT 7 WHERE $1 < ALL(ARRAY[7::smallint, 8])", (b"6",), (23,)),
            ("SELECT 7 WHERE $1 = ANY($2)", (b"word", b"{word}"), (25, 1009)),
            ("SELECT 7 WHERE $1 = ANY('{word}')", (b"word",), (25,)),
            ("SELECT 7 WHERE $1 BETWEEN 2::bigint AND 8::bigint", (b"7",), (20,)),
            ("SELECT 7 WHERE 7 NOT BETWEEN $1 AND $2", (b"8", b"10"), (23, 23)),
            ("SELECT 7 WHERE $1 BETWEEN SYMMETRIC 9 AND 4", (b"7",), (23,)),
            ("SELECT 7 WHERE $1 NOT BETWEEN SYMMETRIC 9 AND 4", (b"3",), (23,)),
            ("SELECT 7 WHERE ($1 || $2) = 'ab'", (b"a", b"b"), (25, 25)),
            ("SELECT 7 WHERE COALESCE($1, 7::bigint) = 7", (None,), (20,)),
            ("SELECT 7 WHERE COALESCE(NULL::smallint, $1, 7) = 7", (b"7",), (23,)),
            ("SELECT 7 WHERE COALESCE($1, $2) = 'word'", (None, b"word"), (25, 25)),
            ("SELECT 7 WHERE COALESCE($1, $1::smallint) = 7", (b"7",), (21,)),
            ("SELECT 7 WHERE CASE WHEN $1 THEN $2 ELSE 0::bigint END = 7",
             (b"true", b"7"), (16, 20)),
            ("SELECT 7 WHERE CASE WHEN false THEN 0::smallint ELSE $1 END = 7", (b"7",), (21,)),
            ("SELECT 7 WHERE CASE WHEN true THEN $1 ELSE $2 END = 'word'", (b"word", None), (25, 25)),
            ("SELECT 7 WHERE CASE 1 WHEN 1 THEN $1 ELSE 0 END = 7", (b"7",), (23,)),
            ("SELECT 7 WHERE ARRAY[$1, 2::bigint] = ARRAY[1::bigint, 2]", (b"1",), (20,)),
            ("SELECT 7 WHERE ARRAY[$1, $2] = ARRAY['a'::text, 'b']", (b"a", b"b"), (25, 25)),
            ("SELECT 7 WHERE ARRAY[$1]::smallint[] = ARRAY[1::smallint]", (b"1",), (21,)),
            ("SELECT 7 WHERE ARRAY[$1, ARRAY[2]] = ARRAY[ARRAY[1], ARRAY[2]]", (b"{1}",), (1007,)),
            ("SELECT 7 WHERE (ARRAY[3, 7])[$1] = 7", (b"2",), (23,)),
            ("SELECT 7 WHERE (ARRAY[ARRAY[7, 8]])[$1][$2] = 8", (b"1", b"2"), (23, 23)),
            ("SELECT 7 WHERE (ARRAY[3, 7, 8])[$1:$2] = ARRAY[7, 8]", (b"2", b"3"), (23, 23)),
            ("SELECT 7 WHERE (ARRAY[3, 7, 8])[:$1] = ARRAY[3, 7]", (b"2",), (23,)),
            ("SELECT 7 WHERE (ARRAY[3, 7])[$1] IS NULL", (None,), (23,)),
            ("SELECT 7 WHERE (ARRAY(SELECT 7))[$1] = 7", (b"1",), (23,)),
            ("SELECT 7 WHERE ($1 & 3::smallint) = 1", (b"5",), (21,)),
            ("SELECT 7 WHERE (8::bigint | $1) = 9", (b"1",), (20,)),
            ("SELECT 7 WHERE (3::smallint << $1) = 12", (b"2",), (23,)),
            ("SELECT 7 WHERE ($1 >> 1) = 2", (b"5",), (23,)),
            ("SELECT 7 WHERE ($1 % 3::smallint) = 2", (b"5",), (21,)),
            ("SELECT 7 WHERE (8::bigint % $1) = 2", (b"3",), (20,)),
            ("SELECT 7 WHERE (5.5 % $1) = 1.5", (b"2.0",), (1700,)),
            ("SELECT 7 WHERE ($1 ^ $2) = 8", (b"2", b"3"), (701, 701)),
            ("SELECT 7 WHERE (2 ^ $1) = 8", (b"3",), (701,)),
            ("SELECT 7 WHERE ($1 ^ 2.0) = 9", (b"3",), (1700,)),
            ("SELECT 7 WHERE ($1 ^ 2::real) = 9", (b"3",), (701,)),
            ("SELECT 7 WHERE ($1 + 2::smallint) = 5", (b"3",), (21,)),
            ("SELECT 7 WHERE (8::bigint - $1) = 5", (b"3",), (20,)),
            ("SELECT 7 WHERE (2.5 * $1) = 5", (b"2",), (1700,)),
            ("SELECT 7 WHERE ($1 / 2::real) = 3", (b"6",), (700,)),
            ("SELECT 7 WHERE (8 / $1) = 4", (b"2",), (23,)),
            ("SELECT 7 WHERE (+$1) = 4", (b"4",), (701,)),
            ("SELECT 7 WHERE (@ $1) = 4", (b"-4",), (701,)),
            ("SELECT 7 WHERE (|/ $1) = 4", (b"16",), (701,)),
            ("SELECT 7 WHERE (||/ $1) = 2", (b"8",), (701,)),
            ("SELECT 7 WHERE (DATE '2000-01-03' - $1) = 2", (b"2000-01-01",), (1082,)),
            ("SELECT 7 WHERE ($1 - TIME '01:00') = INTERVAL '2 hours'", (b"03:00",), (1083,)),
            ("SELECT 7 WHERE ($1 + TIME '01:00') = TIME '03:00'", (b"2 hours",), (1186,)),
            ("SELECT 7 WHERE (TIMESTAMP '2000-01-01' + $1) = TIMESTAMP '2000-01-02'",
             (b"1 day",), (1186,)),
            ("SELECT 7 WHERE ($1 - TIMESTAMPTZ '2000-01-01 00:00:00+00') = INTERVAL '1 day'",
             (b"2000-01-02 00:00:00+00",), (1184,)),
            ("SELECT 7 WHERE ($1 * INTERVAL '2 hours') = INTERVAL '6 hours'", (b"3",), (701,)),
            ("SELECT 7 WHERE (INTERVAL '6 hours' / $1) = INTERVAL '2 hours'", (b"3",), (701,)),
            ("SELECT 7 WHERE ('01:00+02'::timetz - $1) = '23:00+02'::timetz",
             (b"1 day 2 hours",), (1186,)),
            ("SELECT 7 WHERE ($1::interval + '23:00-03'::timetz) = '01:00-03'::timetz",
             (b"2 hours",), (1186,)),
            ("SELECT 7 WHERE (42 || $1) = '42a'", (b"a",), (25,)),
            ("SELECT 7 WHERE ($1 || 'b'::varchar) = 'ab'", (b"a",), (25,)),
            ("SELECT 7 WHERE ($1 || '{}'::jsonb) = '{\"a\":1}'::jsonb", (b'{"a":1}',), (3802,)),
            (r"SELECT 7 WHERE ('\x01'::bytea || $1) = '\x0102'::bytea", (b"\\x02",), (17,)),
        ):
            response = cycle(peer, [parse(sql), describe, bind(inputs), execute],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!H", len(oids)) + b"".join(
                struct.pack("!I", oid) for oid in oids
            )), (sql, response)
            assert response[-1] == (b"D", struct.pack("!Hi1s", 1, 1, b"7")), (sql, response)
        vector = "'1 4294967295'::oidvector"
        sql = f"SELECT $1 = ANY ({vector}), $1 <> ALL ({vector})"
        for supplied_oids in ((), (0,)):
            response = cycle(peer, [parse(sql, supplied_oids), describe], parameter_description=True)
            assert (b"t", struct.pack("!HI", 1, 26)) in response, response
            for value, expected in (
                (struct.pack("!I", 4294967295), struct.pack("!HiBiB", 2, 1, 1, 1, 0)),
                (struct.pack("!I", 2), struct.pack("!HiBiB", 2, 1, 0, 1, 1)),
                (None, struct.pack("!Hii", 2, -1, -1)),
            ):
                assert cycle(peer, [bind((value,), (1,), results=(1,)), execute]) == [(b"D", expected)]
        sql = "SELECT $1 = ANY ($2), $1 <> ALL ($2)"
        response = cycle(peer, [parse(sql, (0, 30)), describe], parameter_description=True)
        assert (b"t", struct.pack("!HII", 2, 26, 30)) in response, response
        vector_header = struct.pack("!IIIII", 1, 0, 26, 2, 0)
        packed_vector = vector_header + struct.pack("!IIII", 4, 1, 4, 4294967295)
        scalar = struct.pack("!I", 4294967295)
        for array, expected in (
            (None, struct.pack("!Hii", 2, -1, -1)),
            (packed_vector, struct.pack("!HiBiB", 2, 1, 1, 1, 0)),
        ):
            assert cycle(peer, [bind((scalar, array), (1,), results=(1,)), execute]) == [(b"D", expected)]
        bad_vector = struct.pack("!IIIII", 1, 0, 26, 2, 1) + packed_vector[20:]
        assert cycle(peer, [bind((scalar, bad_vector), (1,))]) == [(b"E", "22P03")]
        assert cycle(peer, [bind((scalar, packed_vector), (1,), results=(1,)), execute]) == [
            (b"D", struct.pack("!HiBiB", 2, 1, 1, 1, 0))
        ]
        for sql in (
            "SELECT ARRAY[$1][$2]",
            "SELECT ARRAY[7][$1:]",
            "SELECT ARRAY(SELECT 7)[$1]",
            'SELECT ARRAY[\'x\'] COLLATE "C"[$1]',
            'SELECT ARRAY(SELECT \'x\') COLLATE "C"[$1]',
        ):
            for oids in ((), (0,), (705,)):
                assert cycle(peer, [parse(sql, oids)]) == [(b"E", "42601")], (sql, oids)
        for oids in ((), (0,), (705,)):
            response = cycle(peer, [parse("SELECT (ARRAY[$1, 7::bigint])[$2]", oids), describe],
                             parameter_description=True)
            assert response[0] == (b"t", struct.pack("!HII", 2, 20, 23)), response
            for values, formats, expected in (
                ((b"42", b"1"), (), struct.pack("!Hiq", 1, 8, 42)),
                ((struct.pack("!q", 42), struct.pack("!i", 2)), (1,), struct.pack("!Hiq", 1, 8, 7)),
                ((b"42", None), (), struct.pack("!Hi", 1, -1)),
            ):
                assert cycle(peer, [bind(values, formats, results=(1,)), execute]) == [(b"D", expected)]
        assert cycle(peer, [parse("SELECT $1 WHERE $1 = 2")]) == [(b"E", "42P08")]
        assert cycle(peer, [parse("SELECT $1 ? $1")]) == [(b"E", "42P08")]
        assert cycle(peer, [parse("SELECT $1 #- $1")]) == [(b"E", "42P08")]
        assert cycle(peer, [parse("SELECT $1 #>> ARRAY['key'::text]")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT $1 #> $2")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT $1 ->> 0")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT $1 -> $2")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT $1 -> true")]) == [(b"E", "42883")]
        assert cycle(peer, [parse("SELECT $1 & $2")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT $1 >> 1::smallint")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT $1 + $2")]) == [(b"E", "42725")]
        # The bare C server lacks pg_trgm. The native text % text operator
        # wins the string preference for unknown inputs.
        percent = parse("SELECT $1 % $2")
        if peer is peers[0]:
            assert cycle(peer, [percent]) == [(b"E", "42725")]
        else:
            response = cycle(peer, [percent, describe], parameter_description=True)
            row_description = b"\0\1?column?\0" + struct.pack("!IhIhih", 0, 0, 16, 1, -1, 0)
            assert response == [
                (b"t", struct.pack("!HII", 2, 25, 25)), (b"T", row_description)
            ], response
            for other, expected in ((b"cat", 1), (b"dog", 0)):
                assert cycle(peer, [bind((b"cat", other), results=(1,)), execute]) == [
                    (b"D", struct.pack("!HiB", 1, 1, expected))
                ]
        assert cycle(peer, [parse("SELECT true % $1")]) == [(b"E", "42883")]
        assert cycle(peer, [parse("SELECT true ^ $1")]) == [(b"E", "42883")]
        assert cycle(peer, [parse("SELECT $1 - '{}'::jsonb")]) == [(b"E", "42883")]
        assert cycle(peer, [parse("SELECT $1 - true")]) == [(b"E", "42883")]
        assert cycle(peer, [parse("SELECT 1 IS UNKNOWN")]) == [(b"E", "42804")]
        assert cycle(peer, [parse("SELECT $1 ISNULL")]) == [(b"E", "42P18")]
        assert cycle(peer, [parse("SELECT $1 NOTNULL")]) == [(b"E", "42P18")]
        assert cycle(peer, [parse("SELECT NULL IS DISTINCT FROM $1")]) == [(b"E", "42P18")]
        assert cycle(peer, [parse("SELECT 'x' LIKE 'x' ESCAPE $1"), bind(values=(b"!!",)), execute]) == [
            (b"E", "22025")
        ]
        for sql, pattern in (
            ("SELECT 'a' LIKE $1", b"%_\\"),
            ("SELECT 'a'::bytea LIKE $1", b"%_\\"),
            ("SELECT 'ab' LIKE $1", b"%__\\"),
        ):
            assert cycle(peer, [parse(sql), bind((pattern,), (1,)), execute]) == [(b"E", "22025")]
        assert cycle(peer, [parse("SELECT '{}'::json IS DISTINCT FROM NULL::json")]) == [
            (b"E", "42883")
        ]
        for sql, state in (
            ("SELECT ROW(1) IS DISTINCT FROM ROW(1, 2)", "42601"),
            ("SELECT ROW(1) < ROW(1, 2)", "42601"),
            ("SELECT ROW() = ROW()", "0A000"),
            ("SELECT ROW() < ROW()", "0A000"),
            ("SELECT ROW($1, $1) IS DISTINCT FROM ROW(1, 2::bigint)", "42P08"),
            ("SELECT ROW($1, $1::bigint) IS DISTINCT FROM ROW(1, 2)", "42P08"),
            ("SELECT ROW(NULL::json) IS DISTINCT FROM ROW(NULL)", "42883"),
        ):
            assert cycle(peer, [parse(sql)]) == [(b"E", state)], sql
        for sql, state in (
            ("SELECT ROW(ROW(NULL)) IS DISTINCT FROM ROW(ROW(NULL))", "42883"),
            ("SELECT ROW(ROW(1)) IS DISTINCT FROM ROW(ROW(1::bigint))", "42804"),
            ("SELECT ROW(ROW(1)) IS DISTINCT FROM ROW(ROW(1, 2))", "42804"),
        ):
            assert cycle(peer, [parse(sql), bind(), execute]) == [(b"E", state)], sql
        assert peer.query("SELECT ROW(1, 'x'::text, NULL), (ROW(42)).f1") == [["(1,x,)", "42"]]
        assert peer.query("SELECT ROW(q.*, 3) FROM (VALUES (1, 2)) AS q(a,b)") == [["(1,2,3)"]]
        assert peer.query(
            "SELECT EXISTS (SELECT 1 WHERE ROW(q.*) < ROW(2, 0)) "
            "FROM (VALUES (1, 0), (2, 0)) AS q(a,b) ORDER BY q.a"
        ) == [["t"], ["f"]]
        oversized_row = "SELECT ROW(" + ",".join(["0"] * 1665) + ")"
        assert cycle(peer, [parse(oversized_row)]) == [(b"E", "54011")]
        assert peer.query(
            "SELECT EXISTS (SELECT 1 WHERE ROW(q.x, 0) < ROW(2, 0)) "
            "FROM (VALUES (1), (2)) AS q(x) ORDER BY q.x"
        ) == [["t"], ["f"]]
        peer.query("CREATE SEQUENCE binary_row_order_seq")
        try:
            assert peer.query(
                "SELECT ROW(nextval('binary_row_order_seq'), nextval('binary_row_order_seq')) "
                "< ROW(2::bigint, 0::bigint)"
            ) == [["t"]]
            assert peer.query("SELECT currval('binary_row_order_seq')") == [["1"]]
        finally:
            peer.query("DROP SEQUENCE binary_row_order_seq")
        assert peer.query(
            "SELECT EXISTS (SELECT 1 WHERE ROW(ROW(q.x)) IS NOT DISTINCT FROM ROW(ROW(1))) "
            "FROM (VALUES (1), (2)) AS q(x) ORDER BY q.x"
        ) == [["t"], ["f"]]
        assert cycle(peer, [parse("SELECT 1 IN ($1, $1::integer, 2::bigint)")]) == [(b"E", "42P08")]
        assert cycle(peer, [parse("SELECT COALESCE($1, $1::integer, 2::bigint)")]) == [(b"E", "42P08")]
        assert cycle(peer, [parse("SELECT ARRAY[$1, $1::integer, 2::bigint]")]) == [(b"E", "42P08")]
        assert cycle(peer, [parse("SELECT CASE WHEN true THEN $1 ELSE $1::int + 2::bigint END")]) == [
            (b"E", "42P08")
        ]
        assert cycle(peer, [parse("SELECT - $1")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT ~ $1")]) == [(b"E", "42725")]
        for operator in ("+", "-", "*", "/"):
            assert cycle(peer, [parse(f"SELECT $1 {operator} $2")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT DATE '2000-01-01' + $1")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT $1 + DATE '2000-01-01'")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT '01:00+02'::timetz + $1")]) == [(b"E", "42725")]
        assert cycle(peer, [parse("SELECT $1 + '01:00+02'::timetz")]) == [(b"E", "42725")]
        for sql in (
            "SELECT $1 - '01:00+02'::timetz",
            "SELECT $1 / TIME '01:00'",
            "SELECT $1 / INTERVAL '1 day'",
            "SELECT DATE '2000-01-01' * $1",
            "SELECT TIMESTAMP '2000-01-01' / $1",
        ):
            assert cycle(peer, [parse(sql)]) == [(b"E", "42883")]


def verify_starts_with_callable_resolution(peers):
    describe = frame(b"D", b"S\0")
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE FUNCTION public.starts_with(int, int) RETURNS bool LANGUAGE SQL AS 'SELECT false'")
        try:
            for expression in ("starts_with($1, $2)", "pg_catalog.starts_with($1, $2)",
                               "$1 ^@ $2", "$1 OPERATOR(pg_catalog.^@) $2"):
                for oids in ((), (25,), (0, 0), (25, 25)):
                    response = cycle(peer, [
                        parse(f"SELECT {expression}", oids), describe,
                        bind(("a🦉x".encode(), "a🦉".encode()), (1,), (1,)), execute,
                    ], parameter_description=True)
                    assert response[0] == (b"t", struct.pack("!HII", 2, 25, 25)), (expression, oids, response)
                    assert response[-1] == (b"D", struct.pack("!HiB", 1, 1, 1)), (expression, oids, response)
            assert peer.query(
                "SELECT starts_with(1, 2), starts_with('abc', ''), "
                "starts_with('a', 'aa'), starts_with('a🦉', '🦉'), starts_with(NULL, '') IS NULL"
            ) == [["f", "t", "f", "f", "t"]]
            assert peer.query(
                "SELECT oid, prosupport::oid, proisstrict, proleakproof, prosrc "
                "FROM pg_catalog.pg_proc WHERE oid = 3696"
            ) == [["3696", "6242", "t", "t", "text_starts_with"]]
            assert peer.query(
                "SELECT 'abc' ^@ ANY (ARRAY['z','a']), 'abc' ^@ ALL (ARRAY['','ab']), "
                "'abc' ^@ ANY (SELECT 'a'::text), (NULL::text ^@ 'a') IS NULL"
            ) == [["t", "t", "t", "t"]]
            assert peer.query(
                "SELECT oid, oprcode::oid, oprrest::oid, oprjoin::oid, obj_description(oid, 'pg_operator') "
                "FROM pg_catalog.pg_operator WHERE oid = 'pg_catalog.^@(text,text)'::regoperator::oid"
            ) == [["3877", "3696", "3437", "3438", "starts with"]]
            assert cycle(peer, [parse("SELECT 1 ^@ $1")]) == [(b"E", "42883")]
        finally:
            peer.query("DROP FUNCTION public.starts_with(int, int)")


def verify_lsn_arithmetic(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT '0/10'::pg_lsn + 1.5, 1 + '0/10'::pg_lsn, "
            "'0/10'::pg_lsn - 1.5, '0/10'::pg_lsn - '0/11', "
            "'FFFFFFFF/FFFFFFFF'::pg_lsn - '0/0'::pg_lsn, "
            "NULL::pg_lsn + 1"
        ) == [["0/00000012", "0/00000011", "0/0000000F", "-1", "18446744073709551615", None]]
        assert peer.query(
            "SELECT pg_catalog.pg_lsn_mi('0/10','0/11'), pg_catalog.pg_lsn_pli('0/10',1.5), "
            "pg_catalog.numeric_pl_pg_lsn(1,'0/10'), pg_catalog.pg_lsn_mii('0/10',1.5)"
        ) == [["-1", "0/00000012", "0/00000011", "0/0000000F"]]
        assert peer.query(
            "SELECT oid, oprcode::oid, oprresult FROM pg_operator "
            "WHERE oid IN (3228,5025,5026,5027) ORDER BY oid"
        ) == [["3228", "3237", "1700"], ["5025", "5022", "3220"],
              ["5026", "5023", "3220"], ["5027", "5024", "3220"]]
        assert peer.query(
            "SELECT 'pg_catalog.numeric_pl_pg_lsn(numeric,pg_lsn)'::regprocedure::oid"
        ) == [["5023"]]
        assert peer.query(
            "SELECT oid, prosqlbody IS NOT NULL, obj_description(oid,'pg_proc') FROM pg_proc "
            "WHERE oid IN (3237,5022,5023,5024,6103) ORDER BY oid"
        ) == [["3237", "f", "implementation of - operator"],
              ["5022", "f", "implementation of + operator"],
              ["5023", "t", "implementation of + operator"],
              ["5024", "f", "implementation of - operator"],
              ["6103", "f", "convert numeric to pg_lsn"]]
        [[definition]] = peer.query("SELECT pg_get_functiondef(5023)")
        assert definition == (
            "CREATE OR REPLACE FUNCTION pg_catalog.numeric_pl_pg_lsn(numeric, pg_lsn)\n"
            " RETURNS pg_lsn\n LANGUAGE sql\n IMMUTABLE PARALLEL SAFE STRICT COST 1\n"
            "RETURN ($2 + $1)\n"
        )
        peer.query(definition.replace("pg_catalog.numeric_pl_pg_lsn", "public.wire_recreated_lsn_add", 1))
        try:
            assert peer.query("SELECT public.wire_recreated_lsn_add(1.5,'80000000/0')") == [
                ["80000000/00000002"]
            ]
        finally:
            peer.query("DROP FUNCTION public.wire_recreated_lsn_add(numeric,pg_lsn)")
        for expression, oid, result in (
            ("'0/10'::pg_lsn + $1", 1700, b"0/00000012"),
            ("$1 + '0/10'::pg_lsn", 1700, b"0/00000012"),
            ("'0/10'::pg_lsn - $1", 3220, b"14"),
        ):
            expected = (b"t", struct.pack("!HI", 1, oid))
            parameter = b"2" if oid == 1700 else b"0/2"
            frames = cycle(peer, [parse("SELECT " + expression), frame(b"D", b"S\0"),
                                  bind((parameter,)), execute],
                           with_message=True, parameter_description=True)
            assert frames[0] == expected and frames[-1] == (
                b"D", struct.pack("!Hi", 1, len(result)) + result
            ), frames
        for expression, state, message in (
            ("'0/0'::pg_lsn - 1", "22023", "pg_lsn out of range"),
            ("'FFFFFFFF/FFFFFFFF'::pg_lsn + 1", "22023", "pg_lsn out of range"),
            ("'0/0'::pg_lsn + 'NaN'::numeric", "0A000", "cannot add NaN to pg_lsn"),
            ("'0/0'::pg_lsn - 'Infinity'::numeric", "0A000", "cannot convert infinity to pg_lsn"),
        ):
            assert cycle(peer, [parse("SELECT " + expression), bind(), execute], with_message=True) == [
                (b"E", state, message)
            ], expression
        peer.query(
            "CREATE FUNCTION wire_advance_lsn(value pg_lsn, amount numeric) "
            "RETURNS pg_lsn RETURN value + amount"
        )
        try:
            assert cycle(peer, [parse("SELECT wire_advance_lsn($1,$2)"),
                                bind((struct.pack("!Q", 1 << 63), b"1.5"), (1, 0), (1,)),
                                execute]) == [(b"D", struct.pack("!HiQ", 1, 8, (1 << 63) + 2))]
        finally:
            peer.query("DROP FUNCTION wire_advance_lsn(pg_lsn,numeric)")


def verify_numeric_lsn_conversion(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT pg_catalog.pg_lsn(1), pg_catalog.pg_lsn(1.5), "
            "pg_catalog.pg_lsn(-0.49), pg_catalog.pg_lsn('80000000/0'), "
            "pg_catalog.pg_lsn(NULL::numeric)"
        ) == [["0/00000001", "0/00000002", "0/00000000", "80000000/00000000", None]]
        response = cycle(peer, [parse("SELECT pg_catalog.pg_lsn($1)"), frame(b"D", b"S\0"),
                                bind((b"18446744073709551615",), results=(1,)), execute],
                         with_message=True, parameter_description=True)
        assert response[0] == (b"t", struct.pack("!HI", 1, 1700)) and response[-1] == (
            b"D", struct.pack("!HiQ", 1, 8, (1 << 64) - 1)
        ), response
        assert peer.query(
            "SELECT oid, prosrc, prorettype, proisstrict FROM pg_proc "
            "WHERE oid='pg_catalog.pg_lsn(numeric)'::regprocedure"
        ) == [["6103", "numeric_pg_lsn", "3220", "t"]]
        for expression, state in (
            ("pg_catalog.pg_lsn('1.5')", "22P02"),
            ("1.5::pg_lsn", "42846"),
            ("'0/1'::pg_lsn::numeric", "42846"),
        ):
            assert cycle(peer, [parse("SELECT " + expression)]) == [(b"E", state)], expression
        for number, state, message in (
            ("-0.5", "22023", "pg_lsn out of range"),
            ("18446744073709551615.5", "22023", "pg_lsn out of range"),
            ("'NaN'::numeric", "0A000", "cannot convert NaN to pg_lsn"),
            ("'Infinity'::numeric", "0A000", "cannot convert infinity to pg_lsn"),
        ):
            assert cycle(peer, [parse(f"SELECT pg_catalog.pg_lsn({number})"), bind(), execute],
                         with_message=True) == [(b"E", state, message)], number


def verify_unsigned_array_index(peer, type_name, minimum, boundary):
    peer.query(f"CREATE TABLE wire_u64_indexed_array (id int, value {type_name}[])")
    try:
        peer.query(
            "INSERT INTO wire_u64_indexed_array VALUES "
            f"(1,'{{}}'),(2,'{{{minimum}}}'),(3,'{{{boundary}}}'),"
            f"(4,'[0:0]={{{boundary}}}'),(5,'{{{boundary},NULL}}'),"
            f"(6,'{{NULL}}'),(7,NULL),(8,'{{{{{boundary},NULL}}}}')"
        )
        peer.query("CREATE UNIQUE INDEX wire_u64_array_value ON wire_u64_indexed_array (value)")
        assert peer.query("SELECT id FROM wire_u64_indexed_array ORDER BY value NULLS FIRST") == [
            [str(identifier)] for identifier in (7, 1, 2, 4, 3, 5, 8, 6)
        ]
        assert cycle(peer, [parse(
            f"INSERT INTO wire_u64_indexed_array VALUES (9,'[0:0]={{{boundary}}}')"
        ), bind(), frame(b"E", bytes(5))]) == [(b"E", "23505")]
        lsn = type_name == "pg_lsn"
        text = "'0/' || n::text" if lsn else "n::text"
        peer.query(
            "INSERT INTO wire_u64_indexed_array "
            f"SELECT n, ARRAY[({text})::{type_name}] FROM generate_series(100,3099) AS s(n)"
        )
        peer.query("ANALYZE wire_u64_indexed_array")
        query = (
            f"SELECT id FROM wire_u64_indexed_array WHERE value >= '[0:0]={{{boundary}}}'::{type_name}[] "
            "ORDER BY value LIMIT 3"
        )
        plan = peer.query("EXPLAIN (COSTS OFF) " + query)
        assert any("Index Scan" in line[0] for line in plan), (type_name, plan)
        assert peer.query(query) == [["4"], ["3"], ["5"]]
    finally:
        peer.query("DROP TABLE wire_u64_indexed_array")


def verify_unsigned_index(peer, type_name, execute):
    class_oid, family, operators, support = {
        "pg_lsn": (10068, 3253, (3224, 3226, 3222, 3227, 3225), [(1, 3251), (4, 5051)]),
        "xid8": (10053, 5067, (5073, 5075, 5068, 5076, 5074), [(1, 5096), (4, 5051)]),
        "oid8": (8285, 6460, (6445, 6447, 6443, 6448, 6446),
                 [(1, 6463), (2, 6464), (4, 5051), (6, 6465)]),
    }[type_name]
    lsn = type_name == "pg_lsn"
    below, boundary, zero = (
        ("7FFFFFFF/FFFFFFFF", "80000000/00000000", "0/00000000") if lsn
        else ("9223372036854775807", "9223372036854775808", "0")
    )
    peer.query("CREATE UNIQUE INDEX wire_u64_value ON wire_u64_scalar (value)")
    peer.query(f"INSERT INTO wire_u64_scalar VALUES (3,'{below}'),(4,'{boundary}'),(5,'{zero}')")
    ascending = (
        f"SELECT id FROM wire_u64_scalar WHERE value >= '{boundary}'::{type_name} "
        "ORDER BY value LIMIT 2"
    )
    assert peer.query(ascending) == [["4"], ["1"]]
    assert cycle(peer, [
        parse("SELECT id FROM wire_u64_scalar WHERE value >= $1 ORDER BY value DESC"),
        bind((struct.pack("!Q", 1 << 63),), (1,)), execute,
    ]) == [(b"D", struct.pack("!Hi", 1, 1) + identifier) for identifier in (b"1", b"4")]
    assert cycle(peer, [
        parse("INSERT INTO wire_u64_scalar VALUES (6,$1)"),
        bind((struct.pack("!Q", (1 << 64) - 1),), (1,)), execute,
    ]) == [(b"E", "23505")]
    input_text = "'0/' || n::text" if lsn else "n::text"
    peer.query(
        f"INSERT INTO wire_u64_scalar SELECT n, ({input_text})::{type_name} "
        "FROM generate_series(100,3099) AS s(n)"
    )
    peer.query("ANALYZE wire_u64_scalar")
    plan = peer.query("EXPLAIN (COSTS OFF) " + ascending)
    assert any("Index Scan" in line[0] for line in plan), (type_name, plan)
    assert peer.query(ascending) == [["4"], ["1"]]
    assert peer.query(
        "SELECT c.oid,c.opcfamily,a.amopstrategy,a.amopopr::oid "
        "FROM pg_opclass c JOIN pg_amop a ON a.amopfamily=c.opcfamily "
        f"WHERE c.opcname='{type_name}_ops' AND c.opcmethod=403 ORDER BY a.amopstrategy"
    ) == [[str(class_oid), str(family), str(strategy), str(operator)]
          for strategy, operator in enumerate(operators, 1)]
    assert peer.query(
        "SELECT amprocnum,amproc::oid FROM pg_amproc "
        f"WHERE amprocfamily={family} ORDER BY amprocnum"
    ) == [[str(number), str(oid)] for number, oid in support]
    comparator = {"pg_lsn": "pg_lsn_cmp", "xid8": "xid8cmp", "oid8": "btoid8cmp"}[type_name]
    assert peer.query(
        f"SELECT pg_catalog.{comparator}('{below}'::{type_name},'{boundary}'::{type_name}), "
        f"pg_catalog.{comparator}('{boundary}'::{type_name},'{below}'::{type_name})"
    ) == [["-1", "1"]]
    verify_unsigned_array_index(peer, type_name, zero, boundary)


def verify_builtin_parameter_metadata(peers):
    describe = frame(b"D", b"S\0")
    for peer in peers:
        for sql, types in (
            ('SELECT $1 COLLATE "C"', (25,)),
            ('SELECT $1 COLLATE "C" = CURRENT_SCHEMA', (19,)),
            ("SELECT $1 ~ $2", (25, 25)),
            ("SELECT $1 !~ $2", (25, 25)),
            ("SELECT $1 ~* $2", (25, 25)),
            ("SELECT $1 !~* $2", (25, 25)),
            ("SELECT $1 OPERATOR(pg_catalog.~*) $2", (25, 25)),
            ("SELECT $1 OPERATOR(pg_catalog.!~*) $2", (25, 25)),
            ("SELECT $1 COLLATE \"default\" ~ $2", (25, 25)),
            ("SELECT $1 !~ 'pattern'::varchar", (25,)),
            ("SELECT overlay($1 PLACING $2 FROM $3 FOR $4)", (25, 25, 23, 23)),
            ("SELECT overlay($1::bytea PLACING $2::bytea FROM $3)", (17, 17, 23)),
            ("SELECT overlay($1::bit PLACING $2::bit FROM $3)", (1560, 1560, 23)),
            ("SELECT greatest($1, 2::bigint)", (20,)),
            ("SELECT least($1, $2)", (25, 25)),
            ("SELECT greatest($1, $2, 3::smallint)", (21, 21)),
            ("SELECT NULLIF($1, 2::bigint)", (20,)),
            ("SELECT NULLIF(2::bigint, $1)", (20,)),
            ("SELECT NULLIF($1, $2)", (25, 25)),
            ("SELECT NULLIF($1, B'10')", (1560,)),
            ("SELECT B'10' = $1", (1560,)),
            ("SELECT NULLIF($1, '0/10'::pg_lsn)", (3220,)),
            ("SELECT '0/10'::pg_lsn < $1", (3220,)),
            ("""SELECT NULLIF($1, 'z'::"char")""", (18,)),
            ("""SELECT 'z'::"char" < $1""", (18,)),
            ("SELECT NULLIF($1, '1 2'::int2vector)", (22,)),
            ("SELECT '1 2'::int2vector < $1", (22,)),
            ("SELECT NULLIF($1, '42'::xid)", (28,)),
            ("SELECT '42'::xid <> $1", (28,)),
            ("SELECT NULLIF($1, '42'::xid8)", (5069,)),
            ("SELECT '42'::xid8 < $1", (5069,)),
            ("SELECT NULLIF($1, '{42}'::xid8[])", (271,)),
            ("SELECT '{42}'::xid8[] < $1", (271,)),
            ("SELECT NULLIF($1, '42'::regclass)", (26,)),
            ("SELECT $1 < '42'::regtype", (26,)),
            ("SELECT '42'::regnamespace = $1", (26,)),
            ("SELECT '42'::regproc = $1", (26,)),
            ("SELECT NULLIF($1, '42'::regprocedure)", (26,)),
            ("SELECT '42'::regoperator < $1", (26,)),
            ("SELECT NULLIF($1, '42'::oid8)", (6437,)),
            ("SELECT $1 < '42'::oid8", (6437,)),
            ("SELECT NULLIF($1, '{42}'::oid8[])", (6442,)),
            ("SELECT trim(trailing $1 FROM $2)", (25, 25)),
            ("SELECT trim(leading $1 FROM $2::bytea)", (17, 17)),
        ):
            messages = cycle(peer, [parse(sql), describe], parameter_description=True)
            metadata = struct.pack("!H" + "I" * len(types), len(types), *types)
            assert messages and messages[0] == (b"t", metadata), (sql, messages)

        execute = frame(b"E", bytes(5))
        strpos = 'SELECT pg_catalog.strpos($1 COLLATE "C", $2)'
        for oids in ((), (25,), (0, 0), (25, 25)):
            messages = cycle(peer, [
                parse(strpos, oids), describe,
                bind(("a🦉é🦉".encode(), "é🦉".encode()), (1,), (1,)), execute,
            ], parameter_description=True)
            assert messages[0] == (b"t", struct.pack("!HII", 2, 25, 25)), (oids, messages)
            assert messages[-1] == (b"D", struct.pack("!Hii", 1, 4, 3)), (oids, messages)
        assert peer.query(
            "SELECT 'pg_catalog.strpos(text,text)'::regprocedure::oid, "
            "obj_description(868::oid, 'pg_proc'), "
            "strpos('abc', ''), strpos('abc', 'z'), strpos(NULL, '') IS NULL"
        ) == [["868", "position of substring", "1", "0", "t"]]
        source = """FROM (SELECT 'abc'::text COLLATE "POSIX" AS a,
                                 'b'::text COLLATE "C" AS b) AS s"""
        position_result = struct.pack("!Hii", 1, 4, 2)
        for expression, resolved, expected in (
            ("strpos(a, b)", 'strpos(a COLLATE "C", b)', position_result),
            ("position(b IN a)", 'position(b IN (a COLLATE "C"))', position_result),
            ("starts_with(a, b)", 'starts_with(a COLLATE "C", b)', struct.pack("!HiB", 1, 1, 0)),
            ("a ^@ b", 'a COLLATE "C" ^@ b', struct.pack("!HiB", 1, 1, 0)),
        ):
            assert cycle(peer, [parse(f"SELECT {expression} {source}")]) == []
            assert cycle(peer, [bind(), execute], with_message=True) == [
                (b"E", "42P22", "could not determine which collation to use for string comparison")
            ]
            result = cycle(peer, [
                parse(f"SELECT {resolved} {source}"), bind(results=(1,)), execute,
            ])
            assert result == [(b"D", expected)], (expression, result)
        assert cycle(peer, [parse('SELECT $1 COLLATE "C", $1::integer')]) == [(b"E", "42P08")]
        assert cycle(peer, [parse('SELECT pg_collation_for($1 COLLATE "C")')]) == [(b"E", "42P18")]
        assert cycle(peer, [
            parse('SELECT $1 COLLATE "C" = CURRENT_SCHEMA'),
            bind((b"public",), (1,), (1,)), execute,
        ]) == [(b"D", struct.pack("!HiB", 1, 1, 1))]
        conflict = "SELECT least($1, $1::integer, 2::bigint)"
        assert cycle(peer, [parse(conflict), describe]) == [(b"E", "42P08")]
        for sql, oids, values, expected in (
            ("SELECT greatest($1, 2::bigint)", (), (b"2147483648",), b"2147483648"),
            ("SELECT least($1, $2)", (0, 0), (None, b"pear"), b"pear"),
            ("SELECT greatest($1, 2::bigint)", (23,), (b"1",), b"2"),
            ("SELECT NULLIF($1, B'10')", (), (b"11",), b"11"),
            ("SELECT B'10' = $1", (), (b"10",), b"t"),
            ("SELECT NULLIF($1, '0/10'::pg_lsn) = '0/20'::pg_lsn", (), (b"0/20",), b"t"),
            ("SELECT '0/10'::pg_lsn < $1", (), (b"0/20",), b"t"),
            ("""SELECT NULLIF($1, 'z'::"char")""", (), (b"a",), b"a"),
            ("SELECT NULLIF($1, '1 2'::int2vector)", (), (b"-32768 32767",), b"-32768 32767"),
            ("SELECT '1 2'::int2vector < $1", (), (b"1 3",), b"t"),
            ("SELECT NULLIF($1, '42'::xid)", (), (b"4294967295",), b"4294967295"),
            ("SELECT '4294967295'::xid = $1", (23,), (b"-1",), b"t"),
            ("SELECT '4294967295'::xid <> $1", (23,), (b"-1",), b"f"),
            ("SELECT '4294967295'::xid = $1", (21,), (b"-1",), b"t"),
            ("SELECT NULLIF($1, '42'::xid8)", (), (b"18446744073709551615",), b"18446744073709551615"),
            ("SELECT '9223372036854775807'::xid8 < $1", (), (b"9223372036854775808",), b"t"),
            ("SELECT ('4294967298'::xid8)::xid", (), (), b"2"),
            ("SELECT NULLIF($1, '{42}'::xid8[])", (),
             (b"[0:1]={18446744073709551615,NULL}",), b"[0:1]={18446744073709551615,NULL}"),
            ("SELECT '{42}'::xid8[] < $1", (), (b"{9223372036854775808}",), b"t"),
            ("SELECT NULLIF($1, '42'::regclass)", (), (b"4294967295",), b"4294967295"),
            ("SELECT $1 < '42'::regtype", (), (b"41",), b"t"),
            ("SELECT '42'::regnamespace = $1", (), (b"42",), b"t"),
            ("SELECT '42'::regproc = $1", (), (b"42",), b"t"),
            ("SELECT NULLIF($1, '42'::regprocedure)", (), (b"4294967295",), b"4294967295"),
            ("SELECT '42'::regoperator < $1", (), (b"4294967295",), b"t"),
            ("SELECT NULLIF($1, '42'::oid8)", (), (b"18446744073709551615",), b"18446744073709551615"),
            ("SELECT $1 < '9223372036854775808'::oid8", (), (b"9223372036854775807",), b"t"),
            ("SELECT '{42}'::oid8[] < $1", (), (b"{9223372036854775808}",), b"t"),
            ("SELECT trim(trailing $1 FROM $2)", (), (b";", b";a;;"), b";a"),
            ("SELECT trim(leading $1 FROM $2::bytea)", (),
             (b"\\x00ff", b"\\x00ff12ff"), b"\\x12ff"),
        ):
            result = cycle(peer, [parse(sql, oids), bind(values), execute])
            row = (b"D", struct.pack("!Hi", 1, len(expected)) + expected)
            assert result == [row], (sql, result)
        for sql in ("SELECT '42'::xid < $1", "SELECT 42 = '42'::xid"):
            assert cycle(peer, [parse(sql), describe]) == [(b"E", "42883")], sql
        assert cycle(peer, [parse("SELECT '18446744073709551616'::xid8")]) == [(b"E", "22003")]
        sql = "SELECT greatest($1, 2::bigint)"
        large_value = struct.pack("!q", 2147483648)
        result = cycle(peer, [parse(sql), bind((large_value,), (1,), (1,)), execute])
        assert result == [(b"D", struct.pack("!Hi", 1, len(large_value)) + large_value)], result
        sql = "SELECT NULLIF($1, 2::bigint)"
        assert cycle(peer, [parse(sql)]) == []
        for value, expected_value in ((struct.pack("!q", 2), None),
                                      (large_value, large_value), (None, None)):
            result = cycle(peer, [bind((value,), (1,), (1,)), execute])
            expected = (struct.pack("!Hi", 1, -1) if expected_value is None
                        else struct.pack("!Hi", 1, len(expected_value)) + expected_value)
            assert result == [(b"D", expected)], result
        sql = "SELECT NULLIF($1, '0/10'::pg_lsn)"
        value = struct.pack("!Q", 32)
        result = cycle(peer, [parse(sql), bind((value,), (1,), (1,)), execute])
        assert result == [(b"D", struct.pack("!Hi", 1, len(value)) + value)], result
        sql = "SELECT NULLIF($1, '1 2'::int2vector)"
        vector = struct.pack("!iiiiii h i h", 1, 0, 21, 2, 0, 2, -32768, 2, 32767)
        result = cycle(peer, [parse(sql), bind((vector,), (1,), (1,)), execute])
        assert result == [(b"D", struct.pack("!Hi", 1, len(vector)) + vector)], result
        sql = "SELECT NULLIF($1, '42'::xid)"
        value = struct.pack("!I", 0xffffffff)
        result = cycle(peer, [parse(sql), bind((value,), (1,), (1,)), execute])
        assert result == [(b"D", struct.pack("!Hi", 1, len(value)) + value)], result
        sql = "SELECT NULLIF($1, '42'::xid8)"
        value = struct.pack("!Q", 0xffffffffffffffff)
        result = cycle(peer, [parse(sql), bind((value,), (1,), (1,)), execute])
        assert result == [(b"D", struct.pack("!Hi", 1, len(value)) + value)], result
        result = cycle(peer, [parse("SELECT NULLIF($1, '42'::oid8)"),
                              bind((value,), (1,), (1,)), execute])
        assert result == [(b"D", struct.pack("!Hi", 1, len(value)) + value)], result
        for type_name, element_oid, default, largest in (
            ("xid8", 5069, "42", "18446744073709551615"),
            ("oid8", 6437, "42", "18446744073709551615"),
            ("pg_lsn", 3220, "0/0000002A", "FFFFFFFF/FFFFFFFF"),
        ):
            sql = f"SELECT NULLIF($1, '{{{default}}}'::{type_name}[])"
            array = struct.pack("!iiiiiiQi", 1, 1, element_oid, 2, 0, 8, 0xffffffffffffffff, -1)
            result = cycle(peer, [parse(sql), bind((array,), (1,), (1,)), execute])
            assert result == [(b"D", struct.pack("!Hi", 1, len(array)) + array)], result
            peer.query(f'CREATE TABLE wire_u64_scalar (id int, value pg_catalog."{type_name}")')
            peer.query(f"CREATE TABLE wire_u64_array (values_array {type_name}[] DEFAULT '{{{default}}}')")
            try:
                assert cycle(peer, [parse("INSERT INTO wire_u64_scalar VALUES (1,$1), (2,NULL)"),
                                    bind((value,), (1,)), execute]) == []
                assert cycle(peer, [parse("SELECT value FROM wire_u64_scalar ORDER BY id"),
                                    bind(results=(1,)), execute]) == [
                    (b"D", struct.pack("!Hi", 1, 8) + value), (b"D", struct.pack("!Hi", 1, -1))
                ]
                peer.query("INSERT INTO wire_u64_array DEFAULT VALUES")
                assert peer.query("SELECT values_array FROM wire_u64_array") == [[f"{{{default}}}"]]
                assert cycle(peer, [
                    parse("UPDATE wire_u64_array SET values_array=$1 RETURNING values_array"),
                    bind((array,), (1,), results=(1,)), execute,
                ]) == [(b"D", struct.pack("!Hi", 1, len(array)) + array)]
                assert peer.query("SELECT values_array FROM wire_u64_array") == [
                    [f"[0:1]={{{largest},NULL}}"]
                ]
                verify_unsigned_index(peer, type_name, execute)
            finally:
                peer.query("DROP TABLE wire_u64_scalar, wire_u64_array")
        peer.query("BEGIN")
        try:
            assert peer.query("SELECT pg_current_xact_id_if_assigned()") == [[None]]
            xid = peer.query("SELECT pg_current_xact_id()")[0][0]
            assert int(xid) >= 3
            assert peer.query("SELECT pg_current_xact_id_if_assigned()") == [[xid]]
        finally:
            peer.query("ROLLBACK")
        assert peer.query("SELECT pg_current_xact_id_if_assigned()") == [[None]]
        assert peer.query(
            "SELECT oid, prorettype, provolatile, proparallel FROM pg_catalog.pg_proc "
            "WHERE oid IN (5059, 5060) ORDER BY oid"
        ) == [["5059", "5069", "s", "u"], ["5060", "5069", "s", "u"]]
        assert peer.query(
            "SELECT oid, typname, typlen, typalign, typstorage FROM pg_catalog.pg_type "
            "WHERE oid IN (271, 5069, 6437, 6442) ORDER BY oid"
        ) == [["271", "_xid8", "-1", "d", "x"], ["5069", "xid8", "8", "d", "p"],
              ["6437", "oid8", "8", "d", "p"], ["6442", "_oid8", "-1", "d", "x"]]
        sql = """SELECT 'z'::"char" < $1"""
        result = cycle(peer, [parse(sql), bind((b"\xff",), (1,), (1,)), execute])
        assert result == [(b"D", struct.pack("!Hi", 1, 1) + b"\x01")], result


def verify_role_catalog_wire_values(peers):
    execute = frame(b"E", bytes(5))
    describe = frame(b"D", b"S\x00")
    sql = """
        SELECT rolpassword, rolconnlimit, rolvaliduntil, rolconfig, rolinherit, rolbypassrls
        FROM pg_catalog.pg_roles WHERE rolname = $1::name
    """
    columns = (
        (b"rolpassword", 25), (b"rolconnlimit", 23), (b"rolvaliduntil", 1184),
        (b"rolconfig", 1009), (b"rolinherit", 16), (b"rolbypassrls", 16),
    )
    for peer in peers:
        messages = cycle(peer, [parse(sql, (0,)), describe], parameter_description=True)
        assert messages[0] == (b"t", struct.pack("!HI", 1, 19)), messages
        kind, description = messages[1]
        assert kind == b"T" and struct.unpack_from("!H", description)[0] == len(columns)
        offset = 2
        for name, oid in columns:
            end = description.index(b"\x00", offset)
            assert description[offset:end] == name
            assert struct.unpack_from("!I", description, end + 7)[0] == oid
            offset = end + 19
        assert offset == len(description)
        # Fixed-size binary fields carry a length for each value.
        expected = (struct.pack("!Hi", 6, 8) + b"********"
                    + struct.pack("!iiiiiBiB", 4, -1, -1, -1, 1, 1, 1, 1))
        assert cycle(peer, [bind((b"postgres",), (1,), (1,)), execute]) == [(b"D", expected)]


def verify_configuration_routine_catalog(peers):
    execute = frame(b"E", bytes(5))
    describe = frame(b"D", b"S\x00")
    for peer in peers:
        rows = peer.query(
            "SELECT oid, proname, proargtypes, prorettype, prosrc, provolatile, proparallel, "
            "proisstrict, pg_function_is_visible(oid), obj_description(oid, 'pg_proc') "
            "FROM pg_catalog.pg_proc WHERE oid IN (2077, 2078, 3294) ORDER BY oid"
        )
        assert rows == [
            ["2077", "current_setting", "25", "25", "show_config_by_name", "s", "s",
             "t", "t", "SHOW X as a function"],
            ["2078", "set_config", "25 25 16", "25", "set_config_by_name", "v", "u",
             "f", "t", "SET X as a function"],
            ["3294", "current_setting", "25 16", "25", "show_config_by_name_missing_ok",
             "s", "s", "t", "t", "SHOW X as a function, optionally no error for missing variable"],
        ], rows
        assert peer.query("SELECT pg_catalog.current_setting('codex.missing', true)") == [[None]]
        before = peer.query("SELECT pg_catalog.current_setting('application_name')")
        peer.query("BEGIN")
        try:
            assert peer.query(
                "SELECT pg_catalog.set_config('application_name', 'pg-proc-check', true)"
            ) == [["pg-proc-check"]]
            assert peer.query("SELECT pg_catalog.current_setting('application_name')") == [["pg-proc-check"]]
        finally:
            peer.query("ROLLBACK")
        assert peer.query("SELECT pg_catalog.current_setting('application_name')") == before
        bad_literal = "SELECT pg_catalog.current_setting('application_name', 'not-bool')"
        assert cycle(peer, [parse(bad_literal)], with_message=True) == [
            (b"E", "22P02", 'invalid input syntax for type boolean: "not-bool"'),
        ]
        parameter_oids = (25, 16)
        described = cycle(peer, [
            parse("SELECT pg_catalog.current_setting($1, $2) AS setting", (0,)),
            describe,
        ], parameter_description=True)
        assert described[0] == (b"t", struct.pack("!HII", 2, *parameter_oids)), described
        assert described[1][0] == b"T", described
        expected = before[0][0].encode("utf-8")
        for values, formats, expected_row in (
            ((b"application_name", b"false"), (0,), struct.pack("!Hi", 1, len(expected)) + expected),
            ((b"codex.missing", b"\x01"), (1,), struct.pack("!Hi", 1, -1)),
            ((b"application_name", None), (1,), struct.pack("!Hi", 1, -1)),
        ):
            assert cycle(peer, [bind(values, formats, (1,)), execute]) == [(b"D", expected_row)]
        assert cycle(peer, [bind((b"application_name", b"not-bool"), (0,))]) == [(b"E", "22P02")]
        assert cycle(peer, [
            bind((b"application_name", b"\x00"), (1,), (1,)), execute,
        ]) == [(b"D", struct.pack("!Hi", 1, len(expected)) + expected)]


def verify_multiple_ordered_aggregate_spills(peers):
    execute = frame(b"E", bytes(5))
    aggregates = ("sum(DISTINCT i % 47), "
                  "string_agg((i % 7)::text, ',' ORDER BY i DESC)")
    source = "FROM generate_series(1, 8192) AS g(i)"
    grouped = f"SELECT i % 2, {aggregates} {source} GROUP BY 1 ORDER BY 1"
    ungrouped = f"SELECT {aggregates} {source}"
    shorter = ("SELECT length(string_agg(i::text, ',' ORDER BY i DESC)) "
               "FROM generate_series(1, 1800) AS g(i)")
    records = f"SELECT string_agg((i % 7)::text, ',' ORDER BY ROW(i % 11, -i)) {source}"
    expected = [
        [str(parity), str(sum(range(47))),
         ",".join(str(i % 7) for i in range(8192, 0, -1) if i % 2 == parity)]
        for parity in range(2)
    ]
    for peer in peers:
        peer.query("SET work_mem = '64kB'")
        try:
            for quota in ("0", "'64kB'"):
                peer.query("BEGIN")
                try:
                    peer.query(f"SET LOCAL temp_file_limit = {quota}")
                    peer.query("SAVEPOINT ordered_spill")
                    assert cycle(peer, [parse(ungrouped), bind(), execute]) == [(b"E", "53400")], quota
                    peer.query("ROLLBACK TO ordered_spill")
                    if quota == "0":
                        assert cycle(peer, [parse(shorter), bind(), execute]) == [(b"E", "53400")]
                    else:
                        assert peer.query(shorter) == [["7892"]]
                finally:
                    peer.query("ROLLBACK")
            assert peer.query(grouped) == expected
            record_order = sorted(range(1, 8193), key=lambda i: (i % 11, -i))
            assert peer.query(records) == [[",".join(str(i % 7) for i in record_order)]]
        finally:
            peer.query("RESET work_mem")


def verify_shared_ordered_string_aggregates(peers):
    rows = 6000
    query = (
        "SELECT string_agg(payload, ',' ORDER BY id DESC), "
        "string_agg(payload, delimiter ORDER BY id DESC) FROM wire_shared_strings"
    )
    included = [i for i in range(rows, 0, -1) if i % 5]
    expected = [[
        ",".join(str(i) for i in included),
        str(included[0]) + "".join((":" if i % 7 else "") + str(i) for i in included[1:]),
    ]]
    for peer in peers:
        peer.query("CREATE TABLE wire_shared_strings (id integer, payload text, delimiter text)")
        try:
            peer.query(f"INSERT INTO wire_shared_strings SELECT i, CASE WHEN i % 5 <> 0 THEN i::text END, "
                       f"CASE WHEN i % 7 <> 0 THEN ':'::text END FROM generate_series(1,{rows}) AS g(i)")
            peer.query("BEGIN")
            try:
                peer.query("SET LOCAL work_mem = '64kB'")
                peer.query("SET LOCAL temp_file_limit = 0")
                peer.query("SAVEPOINT shared_strings")
                assert cycle(peer, [parse(query), bind(), frame(b"E", bytes(5))]) == [(b"E", "53400")]
                peer.query("ROLLBACK TO shared_strings")
                peer.query("SET LOCAL temp_file_limit = -1")
                assert peer.query(query) == expected
                assert peer.query(query + " WHERE id < 0") == [[None, None]]
                assert peer.query(r"""
                    SELECT string_agg(text_value, text_delimiter ORDER BY id),
                           string_agg(bytes_value, bytes_delimiter ORDER BY id)
                    FROM (VALUES (1, ''::text, ':'::text, '\x'::bytea, '\x7c'::bytea),
                                 (2, '猫🙂', 'é', '\xff', '\x00'),
                                 (3, NULL, '!', NULL, '\x21'),
                                 (4, 'ø', NULL, '\x01', NULL))
                         AS inputs(id, text_value, text_delimiter, bytes_value, bytes_delimiter)
                """) == [["é猫🙂ø", r"\x00ff01"]]
            finally:
                peer.query("ROLLBACK")
        finally:
            peer.query("DROP TABLE wire_shared_strings")


def verify_index_ordered_aggregate(peers):
    execute = frame(b"E", bytes(5))
    rows = 20_000
    values = [str(i) for i in range(1, rows + 1)]
    query = "SELECT string_agg(i::text, ',' ORDER BY {}) FROM wire_aggregate_index"
    for peer in peers:
        peer.query("CREATE TABLE wire_aggregate_index (i integer PRIMARY KEY)")
        try:
            peer.query(f"INSERT INTO wire_aggregate_index SELECT generate_series(1, {rows})")
            peer.query("ANALYZE wire_aggregate_index")
            peer.query("BEGIN")
            try:
                peer.query("SET LOCAL work_mem = '64kB'")
                peer.query("SET LOCAL temp_file_limit = 0")
                assert peer.query(query.format("i")) == [[",".join(values)]]
                descending = ",".join(reversed(values))
                assert peer.query(query.format("i DESC")) == [[descending]]
                combined = (
                    "SELECT string_agg(i::text, ',' ORDER BY i DESC), "
                    "string_agg(i::text, ':' ORDER BY i DESC) FROM wire_aggregate_index"
                )
                assert peer.query(combined) == [[descending, descending.replace(",", ":")]]
                peer.query("SET LOCAL temp_file_limit = -1")
                final_order = ("SELECT generate_series(1, 3) AS n, "
                               "length(string_agg(i::text, ',' ORDER BY i DESC)) "
                               "FROM wire_aggregate_index ORDER BY n DESC LIMIT 1")
                assert peer.query(final_order) == [["3", str(len(descending))]]
                peer.query("SET LOCAL temp_file_limit = 0")
                interleaved = query.format("i % 31, i DESC")
                assert cycle(peer, [parse(interleaved), bind(), execute]) == [(b"E", "53400")]
            finally:
                peer.query("ROLLBACK")
        finally:
            peer.query("DROP TABLE wire_aggregate_index")


def verify_ordered_merge_quota_recovery(peers):
    for peer in peers:
        peer.query("CREATE TABLE wire_merge_quota (i integer)")
        try:
            peer.query("INSERT INTO wire_merge_quota SELECT generate_series(1, 15000)")
            peer.query("""
                CREATE FUNCTION wire_merge_quota_retry() RETURNS integer LANGUAGE plpgsql AS $$
                DECLARE n integer;
                BEGIN
                    BEGIN
                        SELECT length(string_agg(i::text, ',' ORDER BY i % 29, (random()*31)::int))
                          INTO n FROM wire_merge_quota;
                    EXCEPTION WHEN SQLSTATE '53400' THEN
                        n := NULL;
                    END;
                    SELECT length(string_agg(i::text, ',' ORDER BY i % 29, (random()*31)::int))
                      INTO n FROM wire_merge_quota WHERE i <= 7000;
                    RETURN n;
                END
                $$
            """)
            try:
                peer.query("BEGIN")
                try:
                    peer.query("SET LOCAL work_mem = '64kB'")
                    peer.query("SET LOCAL temp_file_limit = '600kB'")
                    assert peer.query("SELECT wire_merge_quota_retry()") == [["33892"]]
                finally:
                    peer.query("ROLLBACK")
            finally:
                peer.query("DROP FUNCTION wire_merge_quota_retry()")
        finally:
            peer.query("DROP TABLE wire_merge_quota")


def verify_strict_ordered_aggregate_inputs(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("CREATE TABLE wire_ordered_nulls (i integer, v integer)")
        try:
            peer.query("INSERT INTO wire_ordered_nulls SELECT i, NULL FROM generate_series(1, 3000) g(i)")
            peer.query("BEGIN")
            try:
                peer.query("SET LOCAL work_mem = '64kB'")
                peer.query("SET LOCAL temp_file_limit = 0")
                for expression, expected in (
                    ("count(DISTINCT NULL::integer)", "0"),
                    ("count(v ORDER BY random())", "0"),
                    ("avg(v::smallint ORDER BY random())", None),
                    ("avg(v::float8 ORDER BY random())", None),
                    ("sum(v::real ORDER BY random())", None),
                    ("min(v ORDER BY random())", None),
                ):
                    assert peer.query(f"SELECT {expression} FROM wire_ordered_nulls") == [[expected]], expression
                peer.query("SAVEPOINT ordered_nulls")
                for expression, error in (
                    ("sum(v ORDER BY random())", "53400"),
                    ("array_agg(v::text ORDER BY random())", "53400"),
                    ("count(v ORDER BY 1 / (i - i) + random()::integer)", "22012"),
                ):
                    sql = f"SELECT {expression} FROM wire_ordered_nulls"
                    assert cycle(peer, [parse(sql), bind(), execute]) == [(b"E", error)], expression
                    peer.query("ROLLBACK TO ordered_nulls")
            finally:
                peer.query("ROLLBACK")
        finally:
            peer.query("DROP TABLE wire_ordered_nulls")


def verify_distinct_aggregate_argument_coercion(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for argument, order, allowed in (
            ("'a'::name", "'a'::name", True),
            ("'a'::name", "('a'::name)::text", False),
            ("'a'", "'a'::text", True),
            ("'a'", "'a'", False),
        ):
            sql = f"SELECT string_agg(DISTINCT {argument}, ',' ORDER BY {order})"
            messages = cycle(peer, [parse(sql)])
            if allowed:
                assert messages == [], (sql, messages)
                assert cycle(peer, [bind(), execute]) == [(b"D", struct.pack("!Hi", 1, 1) + b"a")]
            else:
                assert messages == [(b"E", "42P10")], (sql, messages)
        assert peer.query(r"""
            SELECT string_agg(DISTINCT '\x61', '\x2c'::bytea ORDER BY '\x61'::bytea)
        """) == [[r"\x61"]]


def verify_volatile_ordered_aggregate_inputs(peers):
    for peer in peers:
        peer.query("CREATE SEQUENCE wire_aggregate_order")
        try:
            rows = peer.query("""
                SELECT array_agg(nextval('wire_aggregate_order')::text
                                 ORDER BY -nextval('wire_aggregate_order')),
                       array_agg((nextval('wire_aggregate_order') + 100)::text)
                FROM generate_series(1, 3)
            """)
            assert rows == [["{7,4,1}", "{103,106,109}"]], rows
            rows = peer.query("""
                SELECT string_agg(nextval('wire_aggregate_order')::text,
                                  nextval('wire_aggregate_order')::text
                                  ORDER BY -nextval('wire_aggregate_order'))
                       FILTER (WHERE i <> 2)
                FROM generate_series(1, 3) AS g(i)
            """)
            assert rows == [["131110"]], rows
            assert peer.query("SELECT nextval('wire_aggregate_order')") == [["16"]]
        finally:
            peer.query("DROP SEQUENCE wire_aggregate_order")


def verify_repeated_bind_metadata(peers):
    statement = b"repeat_metadata"
    describe_statement = frame(b"D", b"S" + statement + b"\0")
    describe_portal = frame(b"D", b"P\0")
    execute = frame(b"E", bytes(5))
    parameter_types = (b"t", struct.pack("!HII", 2, 23, 25))
    columns = (
        struct.pack("!H", 2)
        + b"n\0" + struct.pack("!IhIhih", 0, 0, 23, 4, -1, 0)
        + b"label\0" + struct.pack("!IhIhih", 0, 0, 25, -1, -1, 0)
    )
    for peer in peers:
        assert cycle(
            peer, [parse("SELECT $1::integer AS n, $2::text AS label", (0,), name=statement),
                   describe_statement], parameter_description=True
        ) == [parameter_types, (b"T", columns)]
        for value, label, format_code in ((b"7", b"first", 0), (struct.pack("!i", 42), None, 1)):
            row_description = bytearray(columns)
            struct.pack_into("!h", row_description, 2 + len(b"n\0") + 16, format_code)
            row = struct.pack("!Hi", 2, len(value)) + value
            row += struct.pack("!i", -1) if label is None else struct.pack("!i", len(label)) + label
            response = cycle(
                peer, [bind((value, label), (format_code, 0), (format_code, 0), statement=statement),
                       describe_portal, execute, describe_statement], parameter_description=True
            )
            assert response == [(b"T", bytes(row_description)), (b"D", row),
                                parameter_types, (b"T", columns)], response
        assert cycle(peer, [frame(b"C", b"S" + statement + b"\0")]) == []


def verify_named_portal_flush(peers):
    statement = b'flush_statement'
    portal = b'flush_portal'
    flush = frame(b'H', b'')
    sync = frame(b'S', b'')
    execute_one = frame(b'E', portal + b'\0' + struct.pack('!I', 1))
    for peer in peers:
        peer.query('BEGIN')
        peer.socket.sendall(parse('SELECT 7 UNION ALL SELECT 8', name=statement)
                            + bind(statement=statement, portal=portal)
                            + frame(b'D', b'P' + portal + b'\0') + flush)
        assert [peer.receive()[0] for _ in range(3)] == [b'1', b'2', b'T']
        for value in (b'7', b'8'):
            peer.socket.sendall(execute_one + flush)
            assert peer.receive() == (b'D', struct.pack('!Hi1s', 1, 1, value))
            assert peer.receive() == (b's', b'')
        peer.socket.sendall(frame(b'C', b'P' + portal + b'\0')
                            + frame(b'C', b'S' + statement + b'\0') + sync)
        assert peer.receive() == (b'3', b'')
        assert peer.receive() == (b'3', b'')
        assert peer.receive() == (b'Z', b'T')
        peer.socket.sendall(bind(statement=statement, portal=portal) + sync)
        kind, body = peer.receive()
        assert kind == b'E' and peer.error_fields(body).get('C') == '26000'
        assert peer.receive() == (b'Z', b'E')
        peer.query('ROLLBACK')


def verify_named_portal_savepoint_recovery(peers):
    def open_portal(name, sql):
        return [parse(sql, name=name), bind(statement=name, portal=name)]

    def fetch_one(name):
        return frame(b"E", name + b"\0" + struct.pack("!I", 1))

    def row(value):
        return [(b"D", struct.pack("!Hi", 1, len(value)) + value)]

    def unrelated_error(peer):
        assert cycle(peer, [parse("SELECT 1/0"), bind(), fetch_one(b"")]) == [(b"E", "22012")]
        peer.query("ROLLBACK TO portal_checkpoint")

    keep = b"savepoint_keep"
    broken = b"savepoint_broken"
    gone = b"savepoint_gone"
    for peer in peers:
        peer.query("BEGIN")
        assert cycle(peer, open_portal(keep, "SELECT generate_series(1,3)") + [fetch_one(keep)]) == row(b"1")
        broken_sql = "SELECT 1/(id-2) FROM generate_series(1,3) AS rows(id)"
        assert cycle(peer, open_portal(broken, broken_sql) + [fetch_one(broken)]) == row(b"-1")
        peer.query("SAVEPOINT portal_checkpoint")
        assert cycle(peer, open_portal(gone, "SELECT 9")) == []
        unrelated_error(peer)
        assert cycle(peer, [fetch_one(keep)]) == row(b"2")
        assert cycle(peer, [fetch_one(gone)]) == [(b"E", "34000")]
        peer.query("ROLLBACK TO portal_checkpoint")
        assert cycle(peer, [fetch_one(broken)]) == [(b"E", "22012")]
        peer.query("ROLLBACK TO portal_checkpoint")
        assert cycle(peer, [fetch_one(broken)]) == [(b"E", "55000")]
        peer.query("ROLLBACK TO portal_checkpoint")
        assert cycle(peer, [fetch_one(keep)]) == row(b"3")
        peer.query("ROLLBACK")

        peer.query("CREATE TABLE savepoint_returning_probe (id integer PRIMARY KEY)")
        for start_before in (False, True):
            name = b"returning_before" if start_before else b"returning_after"
            peer.query("BEGIN")
            assert cycle(peer, open_portal(
                name, "INSERT INTO savepoint_returning_probe VALUES (1), (2), (3) RETURNING id"
            )) == []
            if start_before:
                assert cycle(peer, [fetch_one(name)]) == row(b"1")
            peer.query("SAVEPOINT portal_checkpoint")
            if not start_before:
                assert cycle(peer, [fetch_one(name)]) == row(b"1")
            unrelated_error(peer)
            assert cycle(peer, [fetch_one(name)]) == row(b"2")
            expected = [["1"], ["2"], ["3"]] if start_before else []
            assert peer.query("SELECT id FROM savepoint_returning_probe ORDER BY id") == expected
            peer.query("ROLLBACK")
        peer.query("BEGIN")
        failed_dml = b"returning_failed"
        assert cycle(peer, open_portal(
            failed_dml, "INSERT INTO savepoint_returning_probe VALUES (1), (1) RETURNING id"
        )) == []
        peer.query("SAVEPOINT portal_checkpoint")
        assert cycle(peer, [fetch_one(failed_dml)]) == [(b"E", "23505")]
        peer.query("ROLLBACK TO portal_checkpoint")
        assert cycle(peer, [fetch_one(failed_dml)]) == [(b"E", "55000")]
        peer.query("ROLLBACK")
        peer.query("DROP TABLE savepoint_returning_probe")

        peer.query("BEGIN")
        peer.query("DECLARE savepoint_fetch_source NO SCROLL CURSOR FOR SELECT generate_series(1,4)")
        fetch = b"savepoint_fetch_portal"
        assert cycle(peer, open_portal(fetch, "FETCH 3 FROM savepoint_fetch_source")) == []
        peer.query("SAVEPOINT portal_checkpoint")
        assert cycle(peer, [fetch_one(fetch)]) == row(b"1")
        unrelated_error(peer)
        assert cycle(peer, [fetch_one(fetch)]) == row(b"2")
        assert peer.query("FETCH NEXT FROM savepoint_fetch_source") == [["4"]]
        peer.query("ROLLBACK")

        peer.query("BEGIN")
        peer.query("DECLARE savepoint_fetch_broken NO SCROLL CURSOR FOR " + broken_sql)
        failed_fetch = b"savepoint_fetch_failed"
        assert cycle(peer, open_portal(failed_fetch, "FETCH 3 FROM savepoint_fetch_broken")) == []
        peer.query("SAVEPOINT portal_checkpoint")
        assert cycle(peer, [fetch_one(failed_fetch)]) == [(b"E", "22012")]
        peer.query("ROLLBACK TO portal_checkpoint")
        assert cycle(peer, [fetch_one(failed_fetch)]) == [(b"E", "55000")]
        peer.query("ROLLBACK")


def verify_extended_explain(peers):
    execute = frame(b"E", bytes(5))
    execute_one = frame(b"E", b"\0" + struct.pack("!I", 1))
    describe_portal = frame(b"D", b"P\0")
    for peer in peers:
        peer.query("CREATE TABLE wire_explain_probe(n integer)")
        peer.query("INSERT INTO wire_explain_probe VALUES (19)")
        try:
            simple = peer.query("EXPLAIN (COSTS OFF) SELECT n FROM wire_explain_probe WHERE n = 19")
            assert len(simple) > 1 and all("\n" not in row[0] for row in simple), simple
            assert any("Seq Scan on wire_explain_probe" in row[0] for row in simple), simple
            for mode, oid in (("TEXT", 25), ("JSON", 114)):
                name = mode.encode()
                columns = struct.pack("!H", 1) + b"QUERY PLAN\0" + struct.pack("!IhIhi", 0, 0, oid, -1, -1)
                sql = (
                    f"EXPLAIN (ANALYZE, TIMING OFF, COSTS OFF, FORMAT {mode}) "
                    "SELECT n FROM wire_explain_probe WHERE n = $1"
                )
                peer.socket.sendall(
                    parse(sql, name=name) + frame(b"D", b"S" + name + b"\0")
                    + bind((struct.pack("!i", 19),), (1,), (1,), statement=name)
                    + describe_portal + execute_one + execute + frame(b"S", b"")
                )
                for expected in (
                    (b"1", b""), (b"t", struct.pack("!HI", 1, 23)), (b"T", columns + b"\0\0"),
                    (b"2", b""), (b"T", columns + b"\0\1"),
                ):
                    actual = peer.receive()
                    assert actual == expected, (actual, expected)
                kind, row = peer.receive()
                assert kind == b"D", (kind, row)
                first = peer.data_row(row)[0]
                assert peer.receive() == (b"s", b"")
                rest = []
                while True:
                    kind, body = peer.receive()
                    if kind == b"C":
                        assert body == b"EXPLAIN\0"
                        break
                    assert kind == b"D", (kind, body)
                    rest.append(peer.data_row(body)[0])
                assert peer.receive() == (b"Z", b"I")
                if mode == "TEXT":
                    assert rest and all("\n" not in line for line in (first, *rest))
                    assert any("Seq Scan on wire_explain_probe" in line for line in (first, *rest))
                else:
                    assert not rest
                    assert json.loads(first)[0]["Plan"]["Actual Rows"] == 1
                    rebound = cycle(peer, [bind((b"20",), (0,), (0,), statement=name), execute])
                    assert len(rebound) == 1 and rebound[0][0] == b"D", rebound
                    assert json.loads(peer.data_row(rebound[0][1])[0])[0]["Plan"]["Actual Rows"] == 0
                assert cycle(peer, [frame(b"C", b"S" + name + b"\0")]) == []
            peer.query("BEGIN")
            try:
                retained = b"wire_explain_retained"
                broken = b"wire_explain_broken"
                execute_retained = frame(b"E", retained + b"\0" + struct.pack("!I", 1))
                execute_broken = frame(b"E", broken + bytes(5))
                response = cycle(peer, [
                    parse("EXPLAIN (FORMAT JSON) SELECT 1"),
                    bind(portal=retained),
                    execute_retained,
                    parse("EXPLAIN (ANALYZE) SELECT 1 / $1::integer"),
                    bind((b"0",), (0,), portal=broken),
                ])
                assert len(response) == 1 and response[0][0] == b"D", response
                peer.query("SAVEPOINT explain_checkpoint")
                assert cycle(peer, [execute_broken]) == [(b"E", "22012")]
                peer.query("ROLLBACK TO explain_checkpoint")
                assert cycle(peer, [execute_retained]) == []
                assert cycle(peer, [execute_broken]) == [(b"E", "55000")]
            finally:
                peer.query("ROLLBACK")
        finally:
            peer.query("DROP TABLE wire_explain_probe")


def verify_extended_show(peers):
    field_type = struct.pack("!IhIhi", 0, 0, 25, -1, -1)
    columns = struct.pack("!H", 1) + b"temp_file_limit\0" + field_type
    for peer in peers:
        original = peer.query("SHOW temp_file_limit")[0][0]
        encoded = original.encode("utf-8")
        new_limit = 128 if original == "64kB" else 64
        peer.query("BEGIN")
        try:
            peer.socket.sendall(
                parse("SHOW temp_file_limit") + frame(b"D", b"S\0")
                + bind((), results=(1,)) + frame(b"D", b"P\0")
                + frame(b"E", b"\0" + struct.pack("!I", 1))
                + frame(b"E", bytes(5)) + frame(b"S", b"")
            )
            expected = [
                (b"1", b""), (b"t", b"\0\0"), (b"T", columns + b"\0\0"),
                (b"2", b""), (b"T", columns + b"\0\1"),
                (b"D", struct.pack("!Hi", 1, len(encoded)) + encoded),
                (b"s", b""), (b"C", b"SHOW\0"), (b"Z", b"T"),
            ]
            for message in expected:
                assert peer.receive() == message
            settings = peer.query("SHOW ALL")
            assert len(settings) > 5
            assert any(row[0] == "work_mem" for row in settings[5:])
            all_columns = struct.pack("!H", 3) + b"".join(
                name + b"\0" + field_type + b"\0\1"
                for name in (b"name", b"setting", b"description")
            )
            show_statement = b"show_all_settings"
            show_portal = b"show_all_settings_portal"
            peer.socket.sendall(
                parse("SHOW ALL", name=show_statement)
                + bind((), results=(1,), statement=show_statement, portal=show_portal)
                + frame(b"D", b"P" + show_portal + b"\0")
                + frame(b"E", show_portal + b"\0" + struct.pack("!I", 5))
                + frame(b"S", b"")
            )
            assert peer.receive() == (b"1", b"")
            assert peer.receive() == (b"2", b"")
            assert peer.receive() == (b"T", all_columns)
            for index, row in enumerate(settings):
                if index == 5:
                    assert peer.receive() == (b"s", b"")
                    assert peer.receive() == (b"Z", b"T")
                    peer.query("SAVEPOINT preserve_show_all")
                    try:
                        peer.query("SELECT 1 / 0")
                    except WireError as error:
                        assert error.sqlstate == "22012"
                    else:
                        raise AssertionError("SAVEPOINT test must enter failed transaction state")
                    peer.query("ROLLBACK TO SAVEPOINT preserve_show_all")
                    old_work_mem = peer.query("SHOW work_mem")[0][0]
                    new_work_mem = 128 if old_work_mem == "64kB" else 64
                    peer.query(f"SET LOCAL work_mem = {new_work_mem}")
                    assert peer.query("SHOW work_mem") == [[f"{new_work_mem}kB"]]
                    peer.socket.sendall(frame(b"E", show_portal + bytes(5)) + frame(b"S", b""))
                kind, body = peer.receive()
                assert kind == b"D" and peer.data_row(body) == row
            assert peer.receive() == (b"C", b"SHOW\0")
            assert peer.receive() == (b"Z", b"T")
            statement = b"set_limit"
            portal = b"set_limit_portal"
            assert cycle(peer, [
                parse(f"SET temp_file_limit = {new_limit}", name=statement),
                bind(statement=statement, portal=portal),
            ]) == []
            assert peer.query("SHOW temp_file_limit") == [[original]]
            assert cycle(peer, [frame(b"E", portal + bytes(5))]) == []
            assert peer.query("SHOW temp_file_limit") == [[f"{new_limit}kB"]]
            assert cycle(peer, [frame(b"C", b"S" + statement + b"\0")]) == []
        finally:
            peer.query("ROLLBACK")
        assert peer.query("SHOW temp_file_limit") == [[original]]
        for name in ("DateStyle", "IntervalStyle", "TimeZone"):
            metadata = struct.pack("!H", 1) + name.encode("ascii") + b"\0" + field_type + b"\0\0"
            assert cycle(
                peer, [parse(f"SHOW {name.lower()}"), frame(b"D", b"S\0")],
                parameter_description=True,
            ) == [(b"t", b"\0\0"), (b"T", metadata)]
        peer.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
        try:
            for sql in ("SHOW temp_file_limit", "SET temp_file_limit = 0", "RESET temp_file_limit"):
                assert cycle(peer, [parse(sql), bind()]) == []
            peer.query("SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
            assert peer.query("SHOW transaction_isolation") == [["read committed"]]
        finally:
            peer.query("ROLLBACK")


def verify_unnamed_portal_lifecycle(peers):
    sync = frame(b'S', b'')
    execute = frame(b'E', bytes(5))
    describe_statement = frame(b'D', b'S\0')
    describe_portal = frame(b'D', b'P\0')

    def expect_missing(peer, request, state):
        peer.socket.sendall(request + sync)
        kind, body = peer.receive()
        assert kind == b'E' and peer.error_fields(body).get('C') == state, (kind, body)
        assert peer.receive() == (b'Z', b'I')

    for peer in peers:
        peer.socket.sendall(parse('SELECT $1::integer') + describe_statement
                            + bind((b'7',)) + bind((b'8',), results=(1,))
                            + describe_portal + execute + sync)
        assert peer.receive() == (b'1', b'')
        assert peer.receive() == (b't', struct.pack('!HI', 1, 23))
        statement_kind, statement_row = peer.receive()
        assert statement_kind == b'T' and statement_row[-2:] == b'\0\0'
        assert [peer.receive() for _ in range(2)] == [(b'2', b'')] * 2
        assert peer.receive() == (b'T', statement_row[:-2] + b'\0\1')
        assert peer.receive() == (b'D', struct.pack('!Hii', 1, 4, 8))
        assert peer.receive() == (b'C', b'SELECT 1\0')
        assert peer.receive() == (b'Z', b'I')
        expect_missing(peer, describe_portal, '34000')

        # Sync ends the implicit transaction and drops its portal. A new
        # Bind can still reuse the unnamed statement until a simple Query.
        assert cycle(peer, [bind((b'9',)), execute]) == [(b'D', struct.pack('!Hi1s', 1, 1, b'9'))]
        assert peer.query('SELECT 10') == [['10']]
        expect_missing(peer, describe_statement, '26000')
        assert cycle(peer, [parse('SELECT 11'), bind(), execute]) == [
            (b'D', struct.pack('!Hi2s', 1, 2, b'11'))
        ]


def verify_portal_cancel(port):
    with contextlib.closing(RawConnection(port, "portal-cancel-observer")) as observer:
        observer.query("CREATE TABLE wire_cancel_target (id integer PRIMARY KEY, value integer)")
        try:
            with contextlib.ExitStack() as clients:
                blocker = clients.enter_context(contextlib.closing(RawConnection(port, "portal-cancel-blocker")))
                target = clients.enter_context(contextlib.closing(RawConnection(port, "portal-cancel-target")))
                target.socket.settimeout(5)
                observer.query("INSERT INTO wire_cancel_target VALUES (1, 0)")
                blocker.query("BEGIN")
                blocker.query("UPDATE wire_cancel_target SET value = 1 WHERE id = 1")
                target.query("BEGIN")
                sql = "UPDATE wire_cancel_target SET value = 2 WHERE id = 1 RETURNING value"
                assert cycle(target, [parse(sql, name=b"cancel"),
                                      bind(statement=b"cancel", portal=b"cancel")]) == []
                target.socket.sendall(frame(b"E", b"cancel\0" + struct.pack("!I", 1)) + frame(b"S", b""))
                assert target.backend_key_data is not None
                pid, = struct.unpack_from("!I", target.backend_key_data)
                deadline = time.monotonic() + 5
                while observer.query(f"SELECT state FROM pg_stat_activity WHERE pid = {pid}") != [["active"]]:
                    assert time.monotonic() < deadline, "portal never began executing"
                    time.sleep(0.02)
                with socket.create_connection(("127.0.0.1", port), timeout=5) as cancel:
                    cancel.sendall(struct.pack("!II", 8 + len(target.backend_key_data), 80877102)
                                   + target.backend_key_data)
                kind, error = target.receive()
                assert kind == b"E" and target.error_fields(error)["C"] == "57014", (kind, error)
                assert target.receive() == (b"Z", b"E")
                target.query("ROLLBACK")
                assert cycle(target, [frame(b"D", b"Pcancel\0")]) == [(b"E", "34000")]
                blocker.query("COMMIT")
                assert target.query("SELECT value FROM wire_cancel_target") == [["1"]]
        finally:
            observer.query("DROP TABLE wire_cancel_target")


def verify_suspended_portal_disconnect(port):
    with contextlib.closing(RawConnection(port, "portal-disconnect-observer")) as observer:
        observer.query("CREATE TABLE wire_disconnect_target (id integer PRIMARY KEY)")
        try:
            with contextlib.closing(RawConnection(port, "portal-disconnect-target")) as target:
                target.query("BEGIN")
                sql = "INSERT INTO wire_disconnect_target VALUES (1), (2) RETURNING id"
                frames = [
                    parse(sql, name=b"disconnect"),
                    bind(statement=b"disconnect", portal=b"disconnect"),
                    frame(b"E", b"disconnect\0" + struct.pack("!I", 1)),
                ]
                target.socket.sendall(b"".join(frames) + frame(b"S", b""))
                assert target.receive() == (b"1", b"")
                assert target.receive() == (b"2", b"")
                assert target.receive() == (b"D", struct.pack("!Hi1s", 1, 1, b"1"))
                assert target.receive() == (b"s", b"")
                assert target.receive() == (b"Z", b"T")
                target.socket.close()
            observer.query("SET statement_timeout = '5s'")
            assert observer.query("SELECT id FROM wire_disconnect_target") == []
            observer.query("INSERT INTO wire_disconnect_target VALUES (1), (2)")
            assert observer.query("SELECT id FROM wire_disconnect_target ORDER BY id") == [["1"], ["2"]]
        finally:
            observer.query("DROP TABLE wire_disconnect_target")


def verify_inet_binary_input(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        response = cycle(peer, [parse("SELECT $1::inet, $1::inet"), frame(b"D", b"S\0")],
                         parameter_description=True)
        assert (b"t", struct.pack("!HI", 1, 869)) in response, response
        for value, binary, text in (
            (bytes((2, 24, 1, 4, 192, 0, 2, 129)), bytes((2, 24, 0, 4, 192, 0, 2, 129)),
             b"192.0.2.129/24"),
            (bytes.fromhex("0340001020010db8000000000000000000000007"),
             bytes.fromhex("0340001020010db8000000000000000000000007"), b"2001:db8::7/64"),
        ):
            expected = struct.pack("!Hi", 2, len(binary)) + binary + struct.pack("!i", len(text)) + text
            assert cycle(peer, [bind((value,), (1,), results=(1, 0)), execute]) == [(b"D", expected)]
        for value, state in (
            (bytes((4,)), "22P03"),
            (bytes((2, 33)), "22P03"),
            (bytes((2, 32, 0, 16)), "22P03"),
            (bytes((2, 32, 0, 4, 127, 0, 0)), "08P01"),
            (bytes((2, 32, 0, 4, 127, 0, 0, 1, 0)), "22P03"),
        ):
            assert cycle(peer, [bind((value,), (1,))]) == [(b"E", state)]
        assert cycle(peer, [bind((None,), (1,), results=(1, 0)), execute]) == [
            (b"D", struct.pack("!Hii", 2, -1, -1))
        ]


def verify_inet_array_binary_input(peers):
    execute = frame(b"E", bytes(5))
    ipv4 = bytes((2, 24, 0, 4, 192, 0, 2, 129))
    ipv6 = bytes.fromhex("0340001020010db8000000000000000000000007")
    header = struct.pack("!iiIiii", 1, 1, 869, 3, -2, len(ipv4))
    rest = struct.pack("!ii", -1, len(ipv6)) + ipv6
    binary = header + ipv4 + rest
    invalid = header + bytes((2, 33)) + ipv4[2:] + rest
    text = b"[-2:0]={192.0.2.129/24,NULL,2001:db8::7/64}"
    expected = struct.pack("!Hi", 2, len(binary)) + binary + struct.pack("!i", len(text)) + text
    for peer in peers:
        response = cycle(peer, [parse("SELECT $1::inet[], $1::inet[]"), frame(b"D", b"S\0")],
                         parameter_description=True)
        assert (b"t", struct.pack("!HI", 1, 1041)) in response, response
        assert cycle(peer, [bind((binary,), (1,), results=(1, 0)), execute]) == [(b"D", expected)]
        assert cycle(peer, [bind((invalid,), (1,))]) == [(b"E", "22P03")]
        assert cycle(peer, [bind((text,), (0,), results=(1, 0)), execute]) == [(b"D", expected)]
        peer.query("CREATE TABLE p13_inet_array_heap (id integer, addresses inet[] DEFAULT '{::1}'::inet[])")
        try:
            peer.query("INSERT INTO p13_inet_array_heap (id) VALUES (1)")
            assert peer.query("SELECT addresses FROM p13_inet_array_heap WHERE id = 1") == [["{::1}"]]
            assert cycle(peer, [parse("INSERT INTO p13_inet_array_heap VALUES (2,$1)"),
                                bind((binary,), (1,)), execute]) == []
            assert cycle(peer, [parse("SELECT addresses, addresses FROM p13_inet_array_heap WHERE id = 2"),
                                bind(results=(1, 0)), execute]) == [(b"D", expected)]
            peer.query("UPDATE p13_inet_array_heap SET addresses[-1] = '10.0.0.1/8' WHERE id = 2")
            assert peer.query("SELECT addresses FROM p13_inet_array_heap WHERE id = 2") == [
                ["[-2:0]={192.0.2.129/24,10.0.0.1/8,2001:db8::7/64}"],
            ]
            peer.query("CREATE UNIQUE INDEX p13_inet_array_idx ON p13_inet_array_heap (addresses,id)")
            peer.query("INSERT INTO p13_inet_array_heap VALUES (6,'[0:0]={10.0.0.1/8}'), "
                       "(5,'{10.0.0.1/8,NULL}'), (4,'{10.0.0.1/8}'), (3,'{10.0.0.1/8}')")
            assert peer.query(
                "SELECT id FROM p13_inet_array_heap WHERE addresses >= '[0:0]={10.0.0.1/8}'::inet[] "
                "AND addresses < '{11.0.0.1/8}'::inet[] ORDER BY addresses,id"
            ) == [["6"], ["3"], ["4"], ["5"]]
            assert cycle(peer, [parse("INSERT INTO p13_inet_array_heap VALUES (3,'{10.0.0.1/8}')"),
                                bind(), execute]) == [(b"E", "23505")]
        finally:
            peer.query("DROP TABLE p13_inet_array_heap")


def verify_xid_array_binary_input(peers):
    execute = frame(b"E", bytes(5))
    binary = struct.pack("!iiIiiiIiIiiI", 1, 1, 28, 4, 1,
                         4, 0, 4, 0x80000000, -1, 4, 0xffffffff)
    text = b"{0,2147483648,NULL,4294967295}"
    expected = struct.pack("!Hi", 2, len(binary)) + binary + struct.pack("!i", len(text)) + text
    negative = bytearray(binary)
    struct.pack_into("!i", negative, 16, -2)
    negative_text = b"[-2:1]=" + text
    negative_row = (struct.pack("!Hi", 2, len(negative)) + negative
                    + struct.pack("!i", len(negative_text)) + negative_text)
    for peer in peers:
        response = cycle(peer, [parse("SELECT $1::xid[], $1::xid[]"), frame(b"D", b"S\0")],
                         parameter_description=True)
        assert (b"t", struct.pack("!HI", 1, 1011)) in response, response
        assert cycle(peer, [bind((binary,), (1,), results=(1, 0)), execute]) == [(b"D", expected)]
        assert cycle(peer, [bind((text,), (0,), results=(1, 0)), execute]) == [(b"D", expected)]
        peer.query("CREATE TABLE p13_xid_array_heap (id int, ids xid[] DEFAULT '{0,NULL}'::xid[])")
        try:
            peer.query("INSERT INTO p13_xid_array_heap (id) VALUES (1)")
            assert peer.query("SELECT ids FROM p13_xid_array_heap WHERE id=1") == [["{0,NULL}"]]
            assert cycle(peer, [parse("INSERT INTO p13_xid_array_heap VALUES (2,$1)"),
                                bind((negative,), (1,)), execute]) == []
            assert cycle(peer, [parse("SELECT ids,ids FROM p13_xid_array_heap WHERE id=2"),
                                bind(results=(1, 0)), execute]) == [(b"D", negative_row)]
            assert cycle(peer, [
                parse("UPDATE p13_xid_array_heap SET ids[-2]=$1 WHERE id=2 RETURNING ids[-2]"),
                bind((struct.pack("!I", 0xffffffff),), (1,), results=(1,)), execute,
            ]) == [(b"D", struct.pack("!HiI", 1, 4, 0xffffffff))]
            peer.query('CREATE TABLE p13_xid_heap (id int, value pg_catalog."xid")')
            try:
                assert cycle(peer, [parse("INSERT INTO p13_xid_heap VALUES (1,$1)"),
                                    bind((struct.pack("!I", 0xffffffff),), (1,)), execute]) == []
                assert peer.query("SELECT value FROM p13_xid_heap") == [["4294967295"]]
            finally:
                peer.query("DROP TABLE p13_xid_heap")
        finally:
            peer.query("DROP TABLE p13_xid_array_heap")


def verify_oid_alias_array_binary_input(peers):
    execute = frame(b"E", bytes(5))
    for type_name, element_oid, array_oid, named_oid, named_input, named_output in (
        ("regproc", 24, 1008, 65, b"{int4eq}", b"{int4eq}"),
        ("regprocedure", 2202, 2207, 65, b'{"int4eq(integer,integer)"}', b'{"int4eq(integer,integer)"}'),
        ("regoperator", 2204, 2209, 96, b'{"=(integer,integer)"}', b'{"=(integer,integer)"}'),
        ("regclass", 2205, 2210, 1259, br'{"\"pg_catalog\".\"pg_class\""}', b"{pg_class}"),
        ("regtype", 2206, 2211, 23, b"{integer}", b"{integer}"),
        ("regnamespace", 4089, 4090, 11, b"{pg_catalog}", b"{pg_catalog}"),
        ("regcollation", 4191, 4192, 950, br'{"\"C\""}', br'{"\"C\""}'),
    ):
        binary = struct.pack("!iiIiiiIiiI", 1, 1, element_oid, 3, 1, 4, 0, -1, 4, 0xffffffff)
        text = (b"{0,NULL,4294967295}" if type_name == "regoperator"
                else b"{-,NULL,4294967295}")
        expected = struct.pack("!Hi", 2, len(binary)) + binary + struct.pack("!i", len(text)) + text
        named_binary = struct.pack("!iiIiiiI", 1, 0, element_oid, 1, 1, 4, named_oid)
        named_row = (struct.pack("!Hi", 2, len(named_binary)) + named_binary
                     + struct.pack("!i", len(named_output)) + named_output)
        for peer in peers:
            response = cycle(peer, [parse(f"SELECT $1::{type_name}[], $1::{type_name}[]"),
                                    frame(b"D", b"S\0")], parameter_description=True)
            assert (b"t", struct.pack("!HI", 1, array_oid)) in response, response
            response = cycle(peer, [bind((binary,), (1,), results=(1, 0)), execute])
            assert response == [(b"D", expected)], (type_name, response)
            assert cycle(peer, [bind((text,), (0,), results=(1, 0)), execute]) == [(b"D", expected)]
            response = cycle(peer, [bind((named_input,), (0,), results=(1, 0)), execute])
            assert response == [(b"D", named_row)], (type_name, response)


def verify_record_array_formats(peers):
    execute = frame(b"E", bytes(5))
    first = struct.pack("!iIiiIi", 2, 23, 4, 1, 25, 1) + b"a"
    second = struct.pack("!iIiiIi", 2, 23, 4, 2, 25, -1)
    binary = (struct.pack("!iiIiii", 1, 0, 2249, 2, 1, len(first)) + first
              + struct.pack("!i", len(second)) + second)
    text = b'{"(1,a)","(2,)"}'
    row = struct.pack("!Hi", 2, len(binary)) + binary + struct.pack("!i", len(text)) + text
    for peer in peers:
        array = "ARRAY[ROW(1, 'a'::text), ROW(2, NULL::text)]"
        assert cycle(peer, [parse(f"SELECT {array}, {array}"),
                            bind(results=(1, 0)), execute]) == [(b"D", row)]
        metadata = cycle(peer, [parse("SELECT $1::record[]"), frame(b"D", b"S\0")],
                         parameter_description=True)
        assert (b"t", struct.pack("!HI", 1, 2287)) in metadata, metadata
        nonnull = struct.pack("!iiIiii", 1, 0, 2249, 1, 1, len(first)) + first
        for value, fmt in ((nonnull, 1), (b'{"(1,a)"}', 0)):
            assert cycle(peer, [bind((value,), (fmt,))], with_message=True) == [
                (b"E", "0A000", "input of anonymous composite types is not implemented")
            ]
        empty = struct.pack("!iiI", 0, 0, 2249)
        only_null = struct.pack("!iiIiii", 1, 1, 2249, 1, -2, -1)
        for value, fmt, output in (
            (None, 1, None), (empty, 1, empty), (only_null, 1, only_null),
            (b"{}", 0, empty), (b"[-2:-2]={NULL}", 0, only_null),
        ):
            expected = struct.pack("!Hi", 1, -1 if output is None else len(output)) + (output or b"")
            assert cycle(peer, [bind((value,), (fmt,), results=(1,)), execute]) == [(b"D", expected)]


def verify_cstring_array_formats(peers):
    execute = frame(b"E", bytes(5))
    utf8 = "é".encode()
    text = b'{"a,b",' + utf8 + b',NULL,""}'
    binary = (struct.pack("!iiIiii", 1, 1, 2275, 4, 1, 3) + b"a,b"
              + struct.pack("!i", len(utf8)) + utf8 + struct.pack("!ii", -1, 0))
    expected = struct.pack("!Hi", 2, len(binary)) + binary + struct.pack("!i", len(text)) + text
    for peer in peers:
        metadata = cycle(peer, [parse("SELECT $1::cstring[], $1::cstring[]"), frame(b"D", b"S\0")],
                         parameter_description=True)
        assert (b"t", struct.pack("!HI", 1, 1263)) in metadata, metadata
        assert cycle(peer, [bind((binary,), (1,), results=(1, 0)), execute]) == [(b"D", expected)]
        for invalid, span in ((b"a\0b", "0x00"), (b"\xff", "0xff")):
            bad_array = struct.pack("!iiIiii", 1, 0, 2275, 1, 1, len(invalid)) + invalid
            assert cycle(peer, [bind((bad_array,), (1,))], with_message=True) == [
                (b"E", "22021", f'invalid byte sequence for encoding "UTF8": {span}')
            ]
        assert cycle(peer, [bind((text,), (0,), results=(1, 0)), execute]) == [(b"D", expected)]
        assert cycle(peer, [parse("SELECT $1::cstring"), bind((utf8,), (1,), results=(1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, len(utf8)) + utf8)
        ]
        empty = struct.pack("!iiI", 0, 0, 2275)
        for expression, message in (
            ("$1 = $2", "an equality operator"),
            ("array_ne($1,$2)", "an equality operator"),
            ("$1 < $2", "a comparison function"),
            ("btarraycmp($1,$2)", "a comparison function"),
        ):
            assert cycle(peer, [parse(f"SELECT {expression}", (1263, 1263)),
                                bind((empty, empty), (1,)), execute], with_message=True) == [
                (b"E", "42883", f"could not identify {message} for type cstring")
            ]
        assert cycle(peer, [parse("SELECT $1 = $2, array_ne($1,$2)", (1263, 1263)),
                            bind((binary, empty), (1,), (1,)), execute]) == [
            (b"D", struct.pack("!HiBiB", 2, 1, 0, 1, 1))
        ]
        for query, operator in (
            ("SELECT $1 ORDER BY 1", "an ordering operator"),
            ("SELECT count(1 ORDER BY $1)", "an ordering operator"),
            ("SELECT DISTINCT $1", "an equality operator"),
            ("SELECT $1 GROUP BY 1", "an equality operator"),
            ("SELECT $1 UNION SELECT $1", "an equality operator"),
            ("SELECT row_number() OVER (PARTITION BY $1)", "an equality operator"),
        ):
            assert cycle(peer, [parse(query, (1263,))], with_message=True) == [
                (b"E", "42883", f"could not identify {operator} for type cstring[]")
            ], query
        for operator, diagnostic in (("<", "a comparison function"), ("=", "an equality operator")):
            query = f"SELECT ROW($1, 0)::record {operator} ROW($2, 1)::record"
            assert cycle(peer, [parse(query, (1263, 1263)), bind((None, None)), execute],
                         with_message=True) == [
                (b"E", "42883", f"could not identify {diagnostic} for type cstring[]")
            ]


def verify_bind_utf8_diagnostics(peers):
    cases = (
        (b"a\0b", "0x00"),
        (b"a\xff\0", "0xff"),
        (b"a\xe2(\xa1!", "0xe2 0x28 0xa1"),
        (b"a\xe2\x82", "0xe2 0x82"),
        (b"\xc0\xaf", "0xc0 0xaf"),
        (b"\xed\xa0\x80", "0xed 0xa0 0x80"),
        (b"\xf4\x90\x80\x80", "0xf4 0x90 0x80 0x80"),
        (b"a" * 5000 + b"\xe2\x82", "0xe2 0x82"),
    )
    for peer in peers:
        assert not cycle(peer, [parse("SELECT $1::text")])
        for fmt in (0, 1):
            for value, span in cases:
                assert cycle(peer, [bind((value,), (fmt,))], with_message=True) == [
                    (b"E", "22021", f'invalid byte sequence for encoding "UTF8": {span}')
                ], (fmt, value)
        value = "é€😀".encode()
        expected = struct.pack("!Hi", 1, len(value)) + value
        assert cycle(peer, [bind((value,), (1,), results=(1,)), frame(b"E", bytes(5))]) == [(b"D", expected)]


def verify_pseudotype_descriptions(peers):
    expected = [
        ["unknown", "pseudo-type representing an undetermined type"],
        ["cstring", "C-style string"],
        ["any", "pseudo-type representing any type"],
        ["anynonarray", "pseudo-type representing a polymorphic base type that is not an array"],
        ["anycompatible", "pseudo-type representing a polymorphic common type"],
        ["anycompatiblearray", "pseudo-type representing an array of polymorphic common type elements"],
    ]
    for peer in peers:
        rows = peer.query(
            "SELECT typname, pg_catalog.obj_description(oid, 'pg_type') "
            "FROM pg_catalog.pg_type WHERE oid IN (705, 2275, 2276, 2776, 5077, 5078) "
            "ORDER BY oid"
        )
        assert rows == expected, rows
        for type_name, reported_type in (
            ("cstring", "cstring"), ("cstring[]", "cstring"), ("record[]", "record[]"),
        ):
            try:
                peer.query(f"CREATE VIEW p13_pseudotype_view AS SELECT NULL::{type_name} AS v")
            except WireError as error:
                assert error.sqlstate == "42P16", error
                assert error.fields["M"] == f'column "v" has pseudo-type {reported_type}', error
            else:
                raise AssertionError(f"view unexpectedly accepted {type_name}")


def verify_partition_and_publication_out_catalog(peers):
    query = (
        "SELECT oid, proname, prosrc, proargtypes, prorettype, proretset, prorows, "
        "provolatile, proisstrict, provariadic, proallargtypes, proargmodes, proargnames, "
        "pg_get_function_result(oid), pg_get_function_identity_arguments(oid), "
        "obj_description(oid, 'pg_proc') FROM pg_catalog.pg_proc "
        "WHERE oid IN (3425, 6119, 6435) ORDER BY oid"
    )
    expected = None
    for peer in peers:
        rows = peer.query(query)
        assert [row[0] for row in rows] == ["3425", "6119", "6435"], rows
        if expected is None:
            expected = rows
        else:
            assert rows == expected, (rows, expected)
        assert peer.query(
            "SELECT 'pg_catalog.pg_partition_ancestors(regclass)'::regprocedure::oid, "
            "'pg_catalog.pg_get_publication_tables(text[])'::regprocedure::oid, "
            "'pg_catalog.pg_get_publication_tables(text[],oid)'::regprocedure::oid"
        ) == [["3425", "6119", "6435"]]
        assert peer.query(
            "SELECT * FROM pg_catalog.pg_partition_ancestors('pg_class'::regclass)"
        ) == []
        assert peer.query(
            "SELECT count(*) FROM pg_catalog.pg_get_publication_tables(VARIADIC ARRAY[]::text[])"
        ) == [["0"]]


def verify_activity_routine_catalog(peers):
    query = (
        "SELECT oid, proname, prosrc, proargtypes, prorettype, proretset, prorows, proisstrict, "
        "provolatile, proparallel, proallargtypes, proargmodes, proargnames, "
        "pg_get_function_result(oid), pg_get_function_identity_arguments(oid), "
        "obj_description(oid, 'pg_proc') FROM pg_catalog.pg_proc WHERE oid = 2022"
    )
    expected = None
    for peer in peers:
        rows = peer.query(query)
        assert len(rows) == 1 and rows[0][0] == "2022", rows
        if expected is None:
            expected = rows
        else:
            assert rows == expected, (rows, expected)
        assert peer.query(
            "SELECT 'pg_catalog.pg_stat_get_activity(integer)'::regprocedure::oid, "
            "pid = pg_backend_pid(), datid IS NOT NULL, usesysid, state, backend_type, "
            "backend_start IS NOT NULL, ssl, gss_auth, leader_pid IS NULL "
            "FROM pg_catalog.pg_stat_get_activity(pg_backend_pid())"
        ) == [["2022", "t", "t", "10", "active", "client backend", "t", "f", "f", "t"]]


def verify_scalar_acl_binary_results(peers):
    for peer in peers:
        for predicate, outcome in (
            ("nspname = 'public'", b"E"),
            ("nspname = 'pg_toast'", b"E"),
            ("false", b"C"),
        ):
            sql = "SELECT nspacl[1] FROM pg_catalog.pg_namespace WHERE " + predicate
            peer.socket.sendall(b"".join((
                parse(sql), bind(results=(1,)), frame(b"D", b"P\0"),
                frame(b"E", bytes(5)), frame(b"S", b""),
            )))
            for expected in (b"1", b"2", b"T", outcome, b"Z"):
                kind, body = peer.receive()
                assert kind == expected, (sql, kind, expected)
                if kind == b"T":
                    _, _, type_oid, type_size, _, format_code = struct.unpack("!IhIhih", body[-18:])
                    assert (type_oid, type_size, format_code) == (1033, 16, 1)
                elif kind == b"E":
                    fields = peer.error_fields(body)
                    assert (fields["C"], fields["M"]) == (
                        "42883", "no binary output function available for type aclitem",
                    ), (sql, fields)
        assert peer.query("SELECT nspacl[1] FROM pg_catalog.pg_namespace WHERE nspname = 'public'") == [
            ["pg_database_owner=UC/pg_database_owner"]
        ]
        for namespace, expected in (
            ("public", [(b"E", "42883", "no binary output function available for type aclitem")]),
            ("pg_toast", [(b"D", struct.pack("!HiiIi", 1, 12, 1, 1033, -1))]),
        ):
            sql = f"SELECT ROW(nspacl[1]) FROM pg_catalog.pg_namespace WHERE nspname = '{namespace}'"
            assert cycle(peer, (parse(sql), bind(results=(1,)), frame(b"E", bytes(5))),
                         with_message=True) == expected


def verify_scalar_acl_text_input(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        peer.query("BEGIN")
        try:
            peer.query('CREATE ROLE "acl ""é"" role"')
            assert peer.query(
                "SELECT 'postgres=w*r/postgres'::aclitem::text, "
                "aclitem('=X/postgres')::text, aclitem '=r/postgres'"
            ) == [["postgres=rw*/postgres", "=X/postgres", "=r/postgres"]]
            for value, expected in (
                ("postgres=w*r/postgres", "postgres=rw*/postgres"),
                ("=X/postgres", "=X/postgres"),
                ('user "acl ""é"" role"=r/postgres', '"acl ""é"" role"=r/postgres'),
                ("pg_read_all_data=rw/postgres", "pg_read_all_data=rw/postgres"),
                ("postgres=r", "postgres=r/postgres"),
                (None, None),
            ):
                encoded = None if value is None else value.encode()
                body = None if expected is None else expected.encode()
                row = struct.pack("!Hi", 1, -1 if body is None else len(body)) + (body or b"")
                assert cycle(peer, [parse("SELECT $1::aclitem", (1033,)), bind([encoded]), execute]) == [
                    (b"D", row)
                ]
        finally:
            peer.query("ROLLBACK")
        for value, sqlstate in (
            ("postgres=z/postgres", "22P02"),
            ("missing_acl_role=r/postgres", "42704"),
            ("postgres=r/", "22P02"),
            ("postgres=r/postgres!", "22P02"),
            ("x" * 64 + "=r/postgres", "42622"),
            ('"' + "é" * 32 + '"=r/postgres', "42622"),
        ):
            assert cycle(peer, [parse("SELECT $1::aclitem", (1033,)), bind([value.encode()]), execute]) == [
                (b"E", sqlstate)
            ]
        for value in (None, bytes(16)):
            assert cycle(peer, [parse("SELECT $1::aclitem", (1033,)), bind([value], formats=(1,)), execute],
                         with_message=True) == [
                (b"E", "42883", "no binary input function available for type aclitem")
            ]


def verify_acl_array_input(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        statement = parse("SELECT $1::aclitem[]", (1034,))
        for value, expected in (
            (b"[0:2]={postgres=w*r/postgres,NULL,=X/postgres}",
             b"[0:2]={postgres=rw*/postgres,NULL,=X/postgres}"),
            (b"{{postgres=r/postgres,NULL},{=X/postgres,postgres=w/postgres}}",
             b"{{postgres=r/postgres,NULL},{=X/postgres,postgres=w/postgres}}"),
            (b"{}", b"{}"),
        ):
            assert cycle(peer, [statement, bind([value]), execute]) == [
                (b"D", struct.pack("!Hi", 1, len(expected)) + expected)
            ]
        assert cycle(peer, [statement, bind([None], formats=(1,), results=(1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, -1))
        ]
        for value, sqlstate in (
            (struct.pack("!iii", 0, 0, 1033), "42883"),
            (struct.pack("!iiiiii", 1, 1, 1033, 1, 1, -1), "42883"),
            (struct.pack("!iii", 0, 0, 23), "42804"),
            (struct.pack("!iiii", 1, 0, 1033, 1), "08P01"),
            (b"", "08P01"),
        ):
            expected = (b"E", sqlstate)
            if sqlstate == "42883":
                expected += ("no binary input function available for type aclitem",)
            assert cycle(peer, [statement, bind([value], formats=(1,)), execute],
                         with_message=sqlstate == "42883") == [expected]


def verify_acl_explode(peers):
    metadata = (
        "SELECT oid, proname, prosrc, proargtypes, prorettype, proretset, prorows, proisstrict, "
        "provolatile, proallargtypes, proargmodes, proargnames, obj_description(oid, 'pg_proc') "
        "FROM pg_catalog.pg_proc WHERE oid = 1689"
    )
    expected = None
    for peer in peers:
        rows = peer.query(metadata)
        assert len(rows) == 1
        if expected is None:
            expected = rows
        assert rows == expected, (rows, expected)
        assert peer.query(
            "SELECT * FROM pg_catalog.aclexplode('[0:1]={postgres=w*r/postgres,=X/postgres}'::aclitem[])"
        ) == [["10", "10", "SELECT", "f"], ["10", "10", "UPDATE", "t"], ["10", "0", "EXECUTE", "f"]]
        assert peer.query(
            "SELECT a.grantor, a.grantee, a.privilege_type, a.is_grantable "
            "FROM pg_catalog.pg_namespace n CROSS JOIN LATERAL pg_catalog.aclexplode(n.nspacl) a "
            "WHERE n.nspname = 'public' ORDER BY a.grantee, a.privilege_type"
        ) == [["6171", "0", "USAGE", "f"], ["6171", "6171", "CREATE", "f"], ["6171", "6171", "USAGE", "f"]]
        assert peer.query("SELECT * FROM aclexplode(NULL::aclitem[])") == []
        assert peer.query("SELECT * FROM aclexplode('{postgres=/postgres}'::aclitem[])") == []
        fields = (struct.pack("!I", 10), struct.pack("!I", 0), b"SELECT", b"\0")
        row = struct.pack("!H", len(fields)) + b"".join(
            struct.pack("!i", len(field)) + field for field in fields
        )
        assert cycle(peer, [parse("SELECT * FROM aclexplode($1::aclitem[])"),
                            bind([b"{=r/postgres}"], results=(1,)), frame(b"E", bytes(5))]) == [
            (b"D", row)
        ]
        for value, sqlstate, message in (
            ("{}", "22023", "ACL arrays must be one-dimensional"),
            ("{{=r/postgres}}", "22023", "ACL arrays must be one-dimensional"),
            ("{NULL}", "22004", "ACL arrays must not contain null values"),
        ):
            assert cycle(peer, [parse("SELECT * FROM aclexplode($1::aclitem[])"),
                                bind([value.encode()]), frame(b"E", bytes(5))],
                         with_message=True) == [(b"E", sqlstate, message)]


def verify_acl_defaults(peers):
    query = (
        "SELECT oid, proname, prosrc, proargtypes, prorettype, proretset, proisstrict, "
        "provolatile, obj_description(oid, 'pg_proc') FROM pg_catalog.pg_proc WHERE oid = 3943"
    )
    expected = None
    for peer in peers:
        rows = peer.query(query)
        assert len(rows) == 1
        if expected is None:
            expected = rows
        assert rows == expected, (rows, expected)
        for abbreviation, acl in (
            ("c", "{}"), ("r", "{postgres=arwdDxtm/postgres}"), ("s", "{postgres=rwU/postgres}"),
            ("d", "{=Tc/postgres,postgres=CTc/postgres}"), ("f", "{=X/postgres,postgres=X/postgres}"),
            ("l", "{=U/postgres,postgres=U/postgres}"), ("L", "{postgres=rw/postgres}"),
            ("n", "{postgres=UC/postgres}"), ("p", "{postgres=sA/postgres}"),
            ("t", "{postgres=C/postgres}"), ("F", "{postgres=U/postgres}"),
            ("S", "{postgres=U/postgres}"), ("T", "{=U/postgres,postgres=U/postgres}"),
        ):
            assert peer.query(f"SELECT pg_catalog.acldefault('{abbreviation}', 10::oid)") == [[acl]]
        assert peer.query("SELECT * FROM aclexplode(acldefault('c', 10::oid))") == []
        assert peer.query("SELECT * FROM aclexplode(acldefault('f', 424242::oid))") == [
            ["424242", "0", "EXECUTE", "f"], ["424242", "424242", "EXECUTE", "f"]
        ]
        assert peer.query("SELECT acldefault('f', NULL::oid), acldefault(NULL, 10::oid)") == [[None, None]]
        for value, displayed in ((b"?", "?"), (b"", r"\000"), (rb"\200", r"\200")):
            assert cycle(peer, [parse('SELECT acldefault($1::"char", 10::oid)'),
                                bind([value]), frame(b"E", bytes(5))],
                         with_message=True) == [
                (b"E", "22023", f'unrecognized object type abbreviation: "{displayed}"')
            ]


def verify_makeaclitem(peers):
    query = (
        "SELECT oid, proname, prosrc, proargtypes, prorettype, proretset, proisstrict, "
        "provolatile, obj_description(oid, 'pg_proc') FROM pg_catalog.pg_proc WHERE oid = 1365"
    )
    expected = None
    for peer in peers:
        rows = peer.query(query)
        assert len(rows) == 1
        if expected is None:
            expected = rows
        assert rows == expected, (rows, expected)
        assert peer.query(
            "SELECT makeaclitem(0::oid, 10::oid, ' TEMP , SELECT, select ', true), "
            "makeaclitem(424242::oid, 4294967295::oid, 'ALTER SYSTEM, MAINTAIN', false), "
            "makeaclitem(0::oid, 10::oid, NULL, true)"
        ) == [["=r*T*/postgres", "424242=Am/4294967295", None]]
        assert peer.query(
            "SELECT * FROM aclexplode(ARRAY[makeaclitem(0::oid, 10::oid, 'EXECUTE, USAGE', true)])"
        ) == [["10", "0", "EXECUTE", "t"], ["10", "0", "USAGE", "t"]]
        statement = parse("SELECT makeaclitem(0::oid, 10::oid, $1, false)")
        execute = frame(b"E", bytes(5))
        value = b"=am/postgres"
        assert cycle(peer, [statement, bind([b"MAINTAIN, INSERT"]), execute]) == [
            (b"D", struct.pack("!Hi", 1, len(value)) + value)
        ]
        for value, bad in (("SELECT,", ""), ("", ""), (" SELECT, bogus ", "bogus"),
                           ("SELECT WITH GRANT OPTION", "SELECT WITH GRANT OPTION"),
                           ("ſELECT", "ſELECT")):
            assert cycle(peer, [statement, bind([value.encode()]), execute], with_message=True) == [
                (b"E", "22023", f'unrecognized privilege type: "{bad}"')
            ]


def verify_aclitem_equality(peers):
    for peer in peers:
        assert peer.query(
            "SELECT oprcanmerge, oprcanhash, oprcode::oid "
            "FROM pg_operator WHERE oid = 974"
        ) == [["f", "t", "1062"]]
        assert peer.query(
            "SELECT aclitemeq(makeaclitem(0, 10, 'SELECT', false), '=r/postgres'), "
            "'=r/postgres'::aclitem = '=r*/postgres', "
            "NULL::aclitem = '=r/postgres', "
            "NULL::aclitem IS DISTINCT FROM '=r/postgres'"
        ) == [["t", "f", None, "t"]]
        assert peer.query(
            "SELECT nspacl[1] = 'postgres=UC/postgres'::aclitem "
            "FROM pg_namespace WHERE nspname = 'pg_catalog'"
        ) == [["t"]]
        assert peer.query(
            "SELECT NULLIF('=r/postgres'::aclitem, '=r/postgres'), "
            "'=r/postgres'::aclitem IN ('=r*/postgres'::aclitem, '=r/postgres'), "
            "'=r/postgres'::aclitem = ANY ('{=r/postgres}'::aclitem[]), "
            "'{=r/postgres}'::aclitem[] <> '{=r*/postgres}'::aclitem[]"
        ) == [[None, "t", "t", "t"]]
        for operator in ("<>", "<"):
            statement = parse(f"SELECT '=r/postgres'::aclitem {operator} 'bad'")
            assert cycle(peer, [statement, bind([]), frame(b"E", bytes(5))]) == [(b"E", "42883")]
        for expression in (
            "'=r/postgres'::aclitem NOT IN ('=r/postgres')",
            "'{=r/postgres}'::aclitem[] < '{}'::aclitem[]",
        ):
            statement = parse(f"SELECT {expression}")
            assert cycle(peer, [statement, bind([]), frame(b"E", bytes(5))]) == [(b"E", "42883")]


def verify_aclitem_hashes(peers):
    expected = None
    for peer in peers:
        rows = peer.query(
            "SELECT hash_aclitem(a), hash_aclitem_extended(a, 0), "
            "hash_aclitem_extended(a, 1), hash_aclitem_extended(a, '-9223372036854775808') "
            "FROM (VALUES ('=r/postgres'::aclitem), ('=r*/postgres'::aclitem), "
            "(makeaclitem(2147483648, 10, 'SELECT', false)), "
            "(makeaclitem(4294967295, 4294967295, 'INSERT', true)), (NULL)) AS v(a)"
        )
        assert [row[:2] for row in rows] == [
            ["12", "12"], ["12", "12"], ["-2147483636", "2147483660"],
            ["-1", "4294967295"], [None, None],
        ], rows
        assert rows[0] == rows[1] and rows[4] == [None] * 4
        if expected is None:
            expected = rows
        assert rows == expected, (rows, expected)
        assert peer.query(
            "SELECT hash_aclitem(nspacl[1]) = hash_aclitem('postgres=UC/postgres') "
            "FROM pg_namespace WHERE nspname = 'pg_catalog'"
        ) == [["t"]]


def verify_acl_containment(peers):
    for peer in peers:
        assert peer.query(
            "SELECT aclcontains('{=ar*/postgres}'::aclitem[], '=r/postgres'), "
            "'{=ar*/postgres}'::aclitem[] @> '=r*/postgres', "
            "'{=ar*/postgres}' @> '=a*/postgres'::aclitem, "
            "'{=a/postgres,=r/postgres}'::aclitem[] @> '=ar/postgres', "
            "'{=r*/postgres}'::aclitem[] @> '{=r/postgres}'::aclitem[], "
            "NULL::aclitem[] @> '=r/postgres'"
        ) == [["t", "t", "f", "f", "f", None]]
        assert peer.query(
            "SELECT nspacl @> '=U/postgres' FROM pg_namespace WHERE nspname = 'pg_catalog'"
        ) == [["t"]]
        assert peer.query("SELECT oprcode::oid FROM pg_operator WHERE oid = 968") == [["1037"]]
        statement = parse("SELECT ARRAY[1] @> '=r/postgres'::aclitem")
        assert cycle(peer, [statement, bind([]), frame(b"E", bytes(5))], with_message=True) == [
            (b"E", "42883", "operator does not exist: integer[] @> aclitem")
        ]
        for expression, value in (
            ("'{=r/postgres}'::aclitem[] @> $1", b"=r/postgres"),
            ("$1 @> '=r/postgres'::aclitem", b"{=r/postgres}"),
        ):
            statement = parse(f"SELECT {expression}")
            assert cycle(peer, [statement, bind([value]), frame(b"E", bytes(5))]) == [
                (b"D", b"\x00\x01\x00\x00\x00\x01t")
            ]
        for value, error in (
            ("{}", ("22023", "ACL arrays must be one-dimensional")),
            ("{{=r/postgres}}", ("22023", "ACL arrays must be one-dimensional")),
            ("{NULL,=r/postgres}", ("22004", "ACL arrays must not contain null values")),
        ):
            statement = parse(f"SELECT '{value}'::aclitem[] @> '=r/postgres'")
            assert cycle(peer, [statement, bind([]), frame(b"E", bytes(5))], with_message=True) == [
                (b"E", *error)
            ]


def verify_legacy_acl_operators(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT oid, oprname, oprcode::oid, oprresult::oid, "
            "obj_description(oid, 'pg_operator') "
            "FROM pg_operator WHERE oid IN (966, 967, 968) ORDER BY oid"
        ) == [
            ["966", "+", "1035", "1034", "add/update ACL item"],
            ["967", "-", "1036", "1034", "remove ACL item"],
            ["968", "@>", "1037", "16", "contains"],
        ]
        assert peer.query(
            "SELECT oid, obj_description(oid, 'pg_proc') FROM pg_proc "
            "WHERE oid IN (329, 777, 1035, 1036, 1037, 1062) ORDER BY oid"
        ) == [
            ["329", "hash"], ["777", "hash"], ["1035", "add/update ACL item"],
            ["1036", "remove ACL item"], ["1037", "contains"],
            ["1062", "implementation of = operator"],
        ]
        assert peer.query(
            "SELECT aclinsert(NULL, '=r/postgres'), aclremove('{}', NULL), "
            "NULL::aclitem[] + '=r/postgres', '{}'::aclitem[] - NULL"
        ) == [[None] * 4]
        for operator, routine in (("+", "aclinsert"), ("-", "aclremove")):
            for expression, values in (
                (f"{routine}('{{}}', '=r/postgres')", []),
                (f"'{{}}'::aclitem[] {operator} $1", [b"=r/postgres"]),
                (f"$1 {operator} '=r/postgres'::aclitem", [b"{}"]),
            ):
                assert cycle(peer, [parse(f"SELECT {expression}"), bind(values), execute],
                             with_message=True) == [
                    (b"E", "0A000", f"{routine} is no longer supported")
                ]


def verify_array_predicate_functions(peers):
    for peer in peers:
        assert peer.query(
            "SELECT oid, oprcom::oid, oprcode::oid, oprrest::oid, oprjoin::oid, "
            "obj_description(oid, 'pg_operator') FROM pg_operator "
            "WHERE oid BETWEEN 2750 AND 2752 ORDER BY oid"
        ) == [
            ["2750", "2750", "2747", "3817", "3818", "overlaps"],
            ["2751", "2752", "2748", "3817", "3818", "contains"],
            ["2752", "2751", "2749", "3817", "3818", "is contained by"],
        ]
        assert peer.query(
            "SELECT arraycontains(ARRAY[1,2], '{2,2}'), "
            "arraycontained(ARRAY['x'::text], ARRAY[['y','x']]), "
            "arrayoverlap(ARRAY[NULL::int], ARRAY[NULL::int]), "
            "arraycontains(ARRAY[NULL::int], '{}'::int[]), "
            "arrayoverlap(NULL, ARRAY[1]), "
            "arraycontains('{=r*/postgres}'::aclitem[], '{=r/postgres}'::aclitem[])"
        ) == [["t", "t", "f", "t", None, "f"]]
        for expression in ("arraycontains(ARRAY[1,2], $1)", "arraycontained($1, ARRAY[1,2])"):
            statement = parse(f"SELECT {expression}")
            assert cycle(peer, [statement, bind([b"{2}"]), frame(b"E", bytes(5))]) == [
                (b"D", b"\x00\x01\x00\x00\x00\x01t")
            ]
        for expression, error in (
            ("arrayoverlap('{}', '{}')", "42804"),
            ("arraycontains(ARRAY[1], ARRAY[1::bigint])", "42883"),
            ("arraycontains('{}'::json[], '{}'::json[])", "42883"),
        ):
            statement = parse(f"SELECT {expression}")
            assert cycle(peer, [statement, bind([]), frame(b"E", bytes(5))]) == [(b"E", error)]


def verify_explicit_database_privileges(peers):
    for peer in peers:
        assert peer.query(
            "SELECT oid, proargtypes, proisstrict, provolatile FROM pg_proc "
            "WHERE oid BETWEEN 2250 AND 2253 ORDER BY oid"
        ) == [
            ["2250", "19 25 25", "t", "s"], ["2251", "19 26 25", "t", "s"],
            ["2252", "26 25 25", "t", "s"], ["2253", "26 26 25", "t", "s"],
        ]
        assert peer.query(
            "SELECT has_database_privilege('public', 'postgres', 'CONNECT'), "
            "has_database_privilege('public', oid, 'CREATE'), "
            "has_database_privilege(10::oid, 'postgres', 'CREATE'), "
            "has_database_privilege(0::oid, oid, 'TEMP'), "
            "has_database_privilege('postgres', 424242::oid, 'CREATE'), "
            "has_database_privilege(424242::oid, 424242::oid, 'CONNECT'), "
            "has_database_privilege(NULL::oid, oid, 'TEMP') "
            "FROM pg_database WHERE datname = 'postgres'"
        ) == [["t", "f", "t", "t", "t", None, None]]
        peer.query("BEGIN")
        try:
            peer.query("CREATE ROLE p13_database_privilege_subject")
            assert peer.query(
                "SELECT has_database_privilege('p13_database_privilege_subject', 'postgres', 'TEMP'), "
                "has_database_privilege('p13_database_privilege_subject', 'postgres', 'CREATE')"
            ) == [["t", "f"]]
        finally:
            peer.query("ROLLBACK")
        statement = parse("SELECT has_database_privilege($1, $2, $3)")
        execute = frame(b"E", bytes(5))
        assert cycle(peer, [statement, bind([b"public", b"postgres", b"TEMP"]), execute]) == [
            (b"D", b"\x00\x01\x00\x00\x00\x01t")
        ]
        for values, error in (
            ([b"PUBLIC", b"postgres", b"invalid"], ("42704", 'role "PUBLIC" does not exist')),
            ([b"public", b"p13_missing_database", b"invalid"],
             ("3D000", 'database "p13_missing_database" does not exist')),
            ([b"public", b"postgres", b"invalid"], ("22023", 'unrecognized privilege type: "invalid"')),
            ([b'bad"role', b"postgres", b"CONNECT"], ("42704", 'role "bad"role" does not exist')),
            ([b"public", b'bad"database', b"CONNECT"], ("3D000", 'database "bad"database" does not exist')),
            ([b"public", b"postgres", b'bad"privilege'], ("22023", 'unrecognized privilege type: "bad"privilege"')),
        ):
            assert cycle(peer, [statement, bind(values), execute], with_message=True) == [(b"E", *error)]


def verify_explicit_role_privileges(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            "SELECT oid, proargtypes, proisstrict, provolatile FROM pg_proc "
            "WHERE oid BETWEEN 2705 AND 2708 ORDER BY oid"
        ) == [
            ["2705", "19 19 25", "t", "s"], ["2706", "19 26 25", "t", "s"],
            ["2707", "26 19 25", "t", "s"], ["2708", "26 26 25", "t", "s"],
        ]
        peer.query("BEGIN")
        try:
            peer.query("CREATE ROLE p13_privilege_subject")
            assert peer.query(
                "SELECT pg_has_role(rolname, rolname, 'USAGE'), "
                "pg_has_role(rolname, oid, 'SET'), "
                "pg_has_role(oid, rolname, 'MEMBER'), "
                "pg_has_role(oid, oid, 'MEMBER WITH ADMIN OPTION'), "
                "pg_has_role(oid, 'postgres', 'USAGE'), "
                "pg_has_role('postgres', oid, 'MEMBER WITH ADMIN OPTION'), "
                "pg_has_role(NULL::oid, oid, 'MEMBER') "
                "FROM pg_roles WHERE rolname = 'p13_privilege_subject'"
            ) == [["t", "t", "t", "f", "f", "t", None]]
            statement = parse("SELECT pg_has_role($1, $2, $3)")
            assert cycle(peer, [statement, bind([b"p13_privilege_subject",
                                                b"p13_privilege_subject", b"SET"]), execute]) == [
                (b"D", b"\x00\x01\x00\x00\x00\x01t")
            ]
        finally:
            peer.query("ROLLBACK")
        assert peer.query(
            "SELECT pg_has_role(424242::oid, 424242::oid, 'USAGE'), "
            "pg_has_role(424242::oid, 424243::oid, 'SET'), "
            "pg_has_role(10::oid, 424242::oid, 'MEMBER WITH ADMIN OPTION')"
        ) == [["t", "f", "t"]]
        for values, error in (
            ([b"public", b"missing_role", b"invalid"], ("42704", 'role "public" does not exist')),
            ([b"postgres", b"p13_privilege_subject", b"invalid"],
             ("42704", 'role "p13_privilege_subject" does not exist')),
            ([b"postgres", b"postgres", b"invalid"], ("22023", 'unrecognized privilege type: "invalid"')),
        ):
            assert cycle(peer, [statement, bind(values), execute], with_message=True) == [(b"E", *error)]


def verify_bootstrap_role_memberships(peers):
    for peer in peers:
        assert peer.query("SELECT * FROM pg_auth_members ORDER BY oid") == [
            ["10000", "3374", "3373", "10", "f", "t", "t"],
            ["10001", "3375", "3373", "10", "f", "t", "t"],
            ["10002", "3377", "3373", "10", "f", "t", "t"],
        ]
        assert peer.query(
            "SELECT pg_has_role(member, roleid, 'MEMBER'), "
            "pg_has_role(member, roleid, 'USAGE'), "
            "pg_has_role(member, roleid, 'SET'), "
            "pg_has_role(member, roleid, 'SET WITH ADMIN OPTION'), "
            "pg_has_role(roleid, member, 'MEMBER') FROM pg_auth_members ORDER BY oid"
        ) == [["t", "t", "t", "f", "f"]] * 3
        assert peer.query(
            "SELECT concat_ws(',', true, 10, 'a', NULL), concat_ws(NULL, 'x'), "
            "concat_ws(',', VARIADIC ARRAY['x',NULL,'y']), "
            "concat_ws(',', VARIADIC ARRAY[]::text[]), "
            "concat_ws(',', VARIADIC NULL::text[])"
        ) == [["t,10,a", None, "x,y", "", None]]
        statement = parse("SELECT concat_ws(',')")
        assert cycle(peer, [statement, bind([]), frame(b"E", bytes(5))]) == [(b"E", "42883")]
        assert peer.query("""SELECT COLLATION FOR (concat_ws(',' COLLATE "POSIX", 'x'))""") == [
            ['"POSIX"']
        ]
        statement = parse("""SELECT concat_ws(',' COLLATE "POSIX", 'x' COLLATE "C")""")
        assert cycle(peer, [statement, bind([]), frame(b"E", bytes(5))]) == [(b"E", "42P21")]


def verify_transactional_role_memberships(peers):
    for peer in peers:
        peer.query("BEGIN")
        try:
            peer.query("CREATE ROLE p13_granted_role")
            peer.query("CREATE ROLE p13_middle_role")
            peer.query("CREATE ROLE p13_member_role")
            peer.query("GRANT p13_granted_role TO p13_middle_role WITH ADMIN OPTION")
            peer.query("GRANT p13_middle_role TO p13_member_role WITH INHERIT FALSE, SET TRUE")
            query = (
                "SELECT pg_has_role('p13_member_role', 'p13_granted_role', 'MEMBER'), "
                "pg_has_role('p13_member_role', 'p13_granted_role', 'USAGE'), "
                "pg_has_role('p13_member_role', 'p13_granted_role', 'SET'), "
                "pg_has_role('p13_member_role', 'p13_granted_role', 'MEMBER WITH ADMIN OPTION')"
            )
            assert peer.query(query) == [["t", "f", "t", "t"]]
            assert peer.query(
                "SELECT admin_option, inherit_option, set_option FROM pg_auth_members m "
                "JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'p13_member_role'"
            ) == [["f", "f", "t"]]
            peer.query("SAVEPOINT cycle_probe")
            try:
                peer.query("GRANT p13_member_role TO p13_granted_role")
            except WireError as error:
                assert error.sqlstate == "0LP01", error
            else:
                raise AssertionError("role membership cycle was accepted")
            peer.query("ROLLBACK TO SAVEPOINT cycle_probe")
            peer.query("REVOKE p13_middle_role FROM p13_member_role")
            assert peer.query(query) == [["f", "f", "f", "f"]]
            peer.socket.sendall(parse("REVOKE SET OPTION FOR p13_middle_role FROM p13_member_role")
                                + bind() + frame(b"E", bytes(5)) + frame(b"S", b""))
            assert peer.receive() == (b"1", b"")
            assert peer.receive() == (b"2", b"")
            kind, body = peer.receive()
            assert kind == b"N"
            fields = peer.error_fields(body)
            assert (fields["S"], fields["C"], fields["M"]) == (
                "WARNING", "01000",
                'role "p13_member_role" has not been granted membership '
                'in role "p13_middle_role" by role "postgres"',
            )
            assert peer.receive() == (b"C", b"REVOKE ROLE\0")
            assert peer.receive() == (b"Z", b"T")
            peer.query("ROLLBACK TO SAVEPOINT cycle_probe")
            assert peer.query(query) == [["t", "f", "t", "t"]]
            row_query = (
                "SELECT m.oid, admin_option, inherit_option, set_option FROM pg_auth_members m "
                "JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'p13_middle_role'"
            )
            (membership_oid, *flags), = peer.query(row_query)
            assert flags == ["t", "t", "t"]
            for option, trailing, expected_flags in (
                ("ADMIN", " RESTRICT", ["f", "t", "t"]),
                ("INHERIT", "", ["f", "f", "t"]),
                ("SET", " CASCADE", ["f", "f", "f"]),
            ):
                peer.query(
                    f"REVOKE {option} OPTION FOR p13_granted_role FROM p13_middle_role{trailing}"
                )
                assert peer.query(row_query) == [[membership_oid, *expected_flags]]
            assert peer.query(query) == [["t", "f", "f", "f"]]
            peer.query("ROLLBACK TO SAVEPOINT cycle_probe")
            assert peer.query(row_query) == [[membership_oid, "t", "t", "t"]]
        finally:
            peer.query("ROLLBACK")


def verify_role_inheritance_default(peers):
    for peer in peers:
        peer.query("BEGIN")
        try:
            peer.query("CREATE ROLE p13_inherit_first")
            peer.query("CREATE ROLE p13_inherit_second")
            peer.query("CREATE ROLE p13_inherit_member NOINHERIT")
            peer.query("GRANT p13_inherit_first TO p13_inherit_member")
            rows = (
                "SELECT target.rolname, m.inherit_option, member.rolinherit "
                "FROM pg_auth_members m JOIN pg_roles target ON target.oid = m.roleid "
                "JOIN pg_roles member ON member.oid = m.member "
                "WHERE member.rolname = 'p13_inherit_member' ORDER BY target.rolname"
            )
            assert peer.query(rows) == [["p13_inherit_first", "f", "f"]]
            peer.query("ALTER ROLE p13_inherit_member INHERIT")
            peer.socket.sendall(parse("GRANT p13_inherit_first TO p13_inherit_member")
                                + bind() + frame(b"E", bytes(5)) + frame(b"S", b""))
            assert peer.receive() == (b"1", b"")
            assert peer.receive() == (b"2", b"")
            kind, body = peer.receive()
            assert kind == b"N"
            fields = peer.error_fields(body)
            assert (fields["S"], fields["C"], fields["M"]) == (
                "NOTICE", "00000",
                'role "p13_inherit_member" has already been granted membership '
                'in role "p13_inherit_first" by role "postgres"',
            )
            assert peer.receive() == (b"C", b"GRANT ROLE\0")
            assert peer.receive() == (b"Z", b"T")
            peer.query("GRANT p13_inherit_second TO p13_inherit_member")
            assert peer.query(rows) == [
                ["p13_inherit_first", "f", "t"], ["p13_inherit_second", "t", "t"],
            ]
            peer.query("GRANT p13_inherit_first TO p13_inherit_member WITH INHERIT TRUE")
            assert peer.query(rows) == [
                ["p13_inherit_first", "t", "t"], ["p13_inherit_second", "t", "t"],
            ]
        finally:
            peer.query("ROLLBACK")


def verify_extended_role_memberships(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        group, member = "wire_role_group", "wire_role_member"
        grant = f"GRANT {group} TO {member} WITH ADMIN OPTION"
        revoke = f"REVOKE {group} FROM {member}"
        membership = f"SELECT pg_has_role('{member}', '{group}', 'MEMBER WITH ADMIN OPTION')"
        operations = (
            (f"CREATE ROLE {group}", b"CREATE ROLE"),
            (f"CREATE ROLE {member}", b"CREATE ROLE"),
            (grant, b"GRANT ROLE"),
        )
        peer.socket.sendall(b"".join(
            parse(sql) + frame(b"D", b"S\0") + bind() + frame(b"D", b"P\0") + execute
            for sql, _ in operations
        ) + frame(b"S", b""))
        for _, tag in operations:
            for expected in (
                (b"1", b""), (b"t", b"\0\0"), (b"n", b""), (b"2", b""),
                (b"n", b""), (b"C", tag + b"\0"),
            ):
                assert peer.receive() == expected
        assert peer.receive() == (b"Z", b"I")
        assert peer.query(membership) == [["t"]]
        peer.query("BEGIN")
        try:
            assert cycle(peer, [parse(revoke), bind(), execute]) == []
            assert peer.query(membership) == [["f"]]
        finally:
            peer.query("ROLLBACK")
        assert peer.query(membership) == [["t"]]
        assert cycle(peer, [
            parse(revoke), bind(), execute,
            parse(f"GRANT {member} TO {member}"), bind(), execute,
        ]) == [(b"E", "0LP01")]
        assert peer.query(membership) == [["t"]]
        assert cycle(peer, [parse(revoke), bind(), execute]) == []
        assert peer.query(membership) == [["f"]]


def verify_rewind_routine_catalog(peers):
    query = (
        "SELECT oid, proname, prosrc, proargtypes, prorettype, proretset, prorows, proisstrict, "
        "provolatile, proallargtypes, proargmodes, proargnames, proacl::text, "
        "obj_description(oid, 'pg_proc') FROM pg_catalog.pg_proc "
        "WHERE oid IN (3295, 3297, 3307, 3827, 3828, 6209) ORDER BY oid"
    )
    expected = None
    for peer in peers:
        rows = peer.query(query)
        assert [row[0] for row in rows] == ["3295", "3297", "3307", "3827", "3828", "6209"], rows
        if expected is None:
            expected = rows
        else:
            assert rows == expected, (rows, expected)
        peer.query("BEGIN")
        try:
            peer.query("CREATE ROLE p12_rewind_acl_probe")
            peer.query(
                "GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text) TO p12_rewind_acl_probe"
            )
            peer.query(
                "GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text, boolean) TO p12_rewind_acl_probe"
            )
            acl = peer.query(
                "SELECT proacl::text FROM pg_catalog.pg_proc WHERE oid IN (3295, 3827, 3828, 6209) ORDER BY oid"
            )
            owner = ["{postgres=X/postgres}"]
            granted = ["{postgres=X/postgres,p12_rewind_acl_probe=X/postgres}"]
            assert acl == [owner, owner, granted, granted], acl
        finally:
            peer.query("ROLLBACK")
        assert peer.query(query) == rows
        assert peer.query("SELECT pg_catalog.pg_read_binary_file(NULL::text) IS NULL") == [["t"]]
        assert peer.query(
            "SELECT octet_length(pg_catalog.pg_read_binary_file('PG_VERSION', 0, 1)), "
            "pg_catalog.pg_read_binary_file(NULL::text, true) IS NULL, "
            "pg_catalog.pg_read_binary_file('base/999999999', true) IS NULL"
        ) == [["1", "t", "t"]]
        for expression, sqlstate in (
            ("pg_read_binary_file('base/999999999', false)", "58P01"),
            ("pg_read_binary_file('PG_VERSION', 0, -1)", "22023"),
        ):
            assert cycle(peer, [parse(f"SELECT {expression}"), bind(), frame(b"E", bytes(5))]) == [
                (b"E", sqlstate)
            ]
        assert peer.query(
            "SELECT (pg_catalog.pg_stat_file('global/pg_control', false)).size > 0, "
            "(pg_catalog.pg_stat_file('base/999999999', true)).size IS NULL"
        ) == [["t", "t"]]


def verify_server_status_routine_catalog(peers):
    routines = (
        (89, "version", "pgsql_version", 25, "s", "PostgreSQL version string"),
        (745, "current_user", "current_user", 19, "s", "current user name"),
        (746, "session_user", "session_user", 19, "s", "session user name"),
        (1137, "pg_get_wal_replay_pause_state", "pg_get_wal_replay_pause_state", 25, "v",
         "get wal replay pause state"),
        (2560, "pg_postmaster_start_time", "pg_postmaster_start_time", 1184, "s", "postmaster start time"),
        (2849, "pg_current_wal_lsn", "pg_current_wal_lsn", 3220, "v", "current wal write location"),
        (2852, "pg_current_wal_insert_lsn", "pg_current_wal_insert_lsn", 3220, "v", "current wal insert location"),
        (3071, "pg_wal_replay_pause", "pg_wal_replay_pause", 2278, "v", "pause wal replay"),
        (3072, "pg_wal_replay_resume", "pg_wal_replay_resume", 2278, "v", "resume wal replay, if it was paused"),
        (3073, "pg_is_wal_replay_paused", "pg_is_wal_replay_paused", 16, "v", "true if wal replay is paused"),
        (3330, "pg_current_wal_flush_lsn", "pg_current_wal_flush_lsn", 3220, "v", "current wal flush location"),
        (3810, "pg_is_in_recovery", "pg_is_in_recovery", 16, "v", "true if server is in recovery"),
        (3820, "pg_last_wal_receive_lsn", "pg_last_wal_receive_lsn", 3220, "v", "current wal flush location"),
        (3821, "pg_last_wal_replay_lsn", "pg_last_wal_replay_lsn", 3220, "v", "last wal replay location"),
        (3830, "pg_last_xact_replay_timestamp", "pg_last_xact_replay_timestamp", 1184, "v",
         "timestamp of last replay xact"),
    )
    oids = ", ".join(str(entry[0]) for entry in routines)
    for peer in peers:
        rows = peer.query(
            "SELECT oid, proname, prosrc, prorettype, provolatile, proparallel, proisstrict, "
            "pg_function_is_visible(oid), obj_description(oid, 'pg_proc') FROM pg_catalog.pg_proc "
            f"WHERE oid IN ({oids}) ORDER BY oid"
        )
        assert rows == [
            [str(oid), name, source, str(result), volatility, "s", "t", "t", description]
            for oid, name, source, result, volatility, description in routines
        ], rows
        signatures = ", ".join(f"'pg_catalog.{name}()'::regprocedure::oid" for _, name, *_ in routines)
        assert peer.query(f"SELECT {signatures}") == [[str(entry[0]) for entry in routines]]
        assert peer.query(
            "SELECT oid, proname, prosrc, proargtypes, prorettype, provolatile, proparallel, "
            "proisstrict, pg_function_is_visible(oid), obj_description(oid, 'pg_proc') "
            "FROM pg_catalog.pg_proc WHERE oid IN (2851, 3165, 3424) ORDER BY oid"
        ) == [
            ["2851", "pg_walfile_name", "pg_walfile_name", "3220", "25", "i", "s", "t", "t",
             "wal filename, given a wal location"],
            ["3165", "pg_wal_lsn_diff", "pg_wal_lsn_diff", "3220 3220", "1700", "i", "s", "t", "t",
             "difference in bytes, given two wal locations"],
            ["3424", "pg_partition_root", "pg_partition_root", "2205", "2205", "i", "s", "t", "t",
             "get top-most partition root parent"],
        ]
        assert peer.query(
            "SELECT 'pg_catalog.pg_walfile_name(pg_lsn)'::regprocedure::oid, "
            "'pg_catalog.pg_wal_lsn_diff(pg_lsn, pg_lsn)'::regprocedure::oid"
        ) == [["2851", "3165"]]
        assert peer.query(
            "SELECT 'pg_catalog.pg_partition_root(regclass)'::regprocedure::oid, "
            "pg_catalog.pg_partition_root('pg_class'::regclass), "
            'pg_catalog."current_user"(), pg_catalog."session_user"()'
        ) == [["3424", None, "postgres", "postgres"]]
        assert peer.query(
            "SELECT pg_current_wal_insert_lsn() >= pg_current_wal_lsn(), "
            "pg_current_wal_lsn() >= pg_current_wal_flush_lsn()"
        ) == [["t", "t"]]
        peer.query("CREATE TABLE wal_insert_probe (id integer)")
        try:
            [[before]] = peer.query("SELECT pg_current_wal_insert_lsn()")
            peer.query("INSERT INTO wal_insert_probe VALUES (1)")
            assert peer.query(f"SELECT pg_current_wal_insert_lsn() > '{before}'::pg_lsn") == [["t"]]
        finally:
            peer.query("DROP TABLE wal_insert_probe")


def verify_additional_native_catalog_signatures(peers):
    routines = (
        (861, "current_database()", "current_database", "", 19, "s", "s",
         "name of the current database"),
        (1402, "current_schema()", "current_schema", "", 19, "s", "u",
         "current schema name"),
        (1403, "current_schemas(boolean)", "current_schemas", "16", 1003, "s", "u",
         "current schema search list"),
         (320, "width_bucket(double precision,double precision,double precision,integer)",
          "width_bucket_float8", "701 701 701 23", 23, "i", "s",
          "bucket number of operand in equal-width histogram"),
         (2170, "width_bucket(numeric,numeric,numeric,integer)",
          "width_bucket_numeric", "1700 1700 1700 23", 23, "i", "s",
          "bucket number of operand in equal-width histogram"),
         (3218, "width_bucket(anycompatible,anycompatiblearray)",
          "width_bucket_array", "5077 5078", 23, "i", "s",
          "bucket number of operand given a sorted array of bucket lower bounds"),
        (2621, "pg_reload_conf()", "pg_reload_conf", "", 16, "v", "s",
         "reload configuration files"),
        (2171, "pg_cancel_backend(integer)", "pg_cancel_backend", "23", 16, "v", "s",
         "cancel a server process' current query"),
        (2096, "pg_terminate_backend(integer,bigint)", "pg_terminate_backend", "23 20", 16, "v", "s",
         "terminate a server process"),
        (3780, "pg_drop_replication_slot(name)", "pg_drop_replication_slot", "19", 2278, "v", "u",
         "drop a replication slot"),
        (877, "substr(text,integer,integer)", "text_substr", "25 23 23", 25, "i", "s",
         "extract portion of string"),
        (1216, "col_description(oid,integer)", "", "26 23", 25, "s", "s",
         "get description for table column"),
        (883, "substr(text,integer)", "text_substr_no_len", "25 23", 25, "i", "s",
         "extract portion of string"),
        (1574, "nextval(regclass)", "nextval_oid", "2205", 20, "v", "u", "sequence next value"),
        (1575, "currval(regclass)", "currval_oid", "2205", 20, "v", "u", "sequence current value"),
        (1576, "setval(regclass,bigint)", "setval_oid", "2205 20", 20, "v", "u", "set sequence value"),
        (1765, "setval(regclass,bigint,boolean)", "setval3_oid", "2205 20 16", 20, "v", "u",
         "set sequence value and is_called status"),
        (1621, "chr(integer)", "chr", "23", 25, "i", "s", "convert int4 to char"),
        (2085, "substr(bytea,integer,integer)", "bytea_substr", "17 23 23", 17, "i", "s",
         "extract portion of string"),
        (2086, "substr(bytea,integer)", "bytea_substr_no_len", "17 23", 17, "i", "s",
         "extract portion of string"),
        (2943, "txid_current()", "pg_current_xact_id", "", 20, "s", "u", "get current transaction ID"),
        (3809, "pg_export_snapshot()", "pg_export_snapshot", "", 25, "v", "u",
         "export a snapshot"),
        (6120, "pg_get_replica_identity_index(regclass)", "pg_get_replica_identity_index",
         "2205", 2205, "s", "s", "oid of replica identity index if any"),
        (6121, "pg_relation_is_publishable(regclass)", "pg_relation_is_publishable", "2205", 16, "s", "s",
         "returns whether a relation can be part of a publication"),
        (6174, "pg_get_statisticsobjdef_columns(oid)", "pg_get_statisticsobjdef_columns", "26", 25, "s", "s",
         "extended statistics columns"),
    )
    record_routines = (
        (3779, "pg_create_physical_replication_slot(name,boolean,boolean)", "19 16 16",
         "{19,16,16,19,3220}", "{i,i,i,o,o}", "{slot_name,immediately_reserve,temporary,slot_name,lsn}",
         "slot_name name, immediately_reserve boolean DEFAULT false, temporary boolean DEFAULT false",
         "OUT slot_name name, OUT lsn pg_lsn", 2),
        (3786, "pg_create_logical_replication_slot(name,name,boolean,boolean,boolean)", "19 19 16 16 16",
         "{19,19,16,16,16,19,3220}", "{i,i,i,i,i,o,o}", "{slot_name,plugin,temporary,twophase,failover,slot_name,lsn}",
         "slot_name name, plugin name, temporary boolean DEFAULT false, twophase boolean DEFAULT false, "
         "failover boolean DEFAULT false", "OUT slot_name name, OUT lsn pg_lsn", 3),
        (3878, "pg_replication_slot_advance(name,pg_lsn)", "19 3220",
         "{19,3220,19,3220}", "{i,i,o,o}", "{slot_name,upto_lsn,slot_name,end_lsn}",
         "slot_name name, upto_lsn pg_lsn", "OUT slot_name name, OUT end_lsn pg_lsn", 0),
    )
    for peer in peers:
        for oid, signature, args, all_args, modes, names, inputs, outputs, defaults in record_routines:
            assert peer.query(
                "SELECT oid, proargtypes, proallargtypes, proargmodes, proargnames, "
                "pronargdefaults, prorettype, pg_get_function_arguments(oid), "
                "pg_get_function_identity_arguments(oid), pg_get_function_result(oid) "
                "FROM pg_catalog.pg_proc "
                f"WHERE oid = 'pg_catalog.{signature}'::regprocedure::oid"
            ) == [[str(oid), args, all_args, modes, names, str(defaults), "2249",
                   f"{inputs}, {outputs}", f"{inputs.replace(' DEFAULT false', '')}, {outputs}", "record"]]
        assert peer.query(
            "SELECT oid, proargtypes, proallargtypes, proargmodes, pronargs, "
            "proisstrict, proparallel, pg_get_function_result(oid) FROM pg_catalog.pg_proc "
            "WHERE oid IN ('pg_catalog.pg_stat_get_wal_receiver()'::regprocedure::oid, "
            "'pg_catalog.pg_control_checkpoint()'::regprocedure::oid) ORDER BY oid"
        ) == [
            ["3317", "", "{23,25,3220,23,3220,3220,23,1184,1184,3220,1184,25,25,23,25}",
             "{" + ",".join(["o"] * 15) + "}", "0", "f", "r", "record"],
            ["3442", "", "{3220,3220,25,23,23,16,16,25,6437,28,20,28,26,28,28,26,28,28,23,1184}",
             "{" + ",".join(["o"] * 20) + "}", "0", "t", "s", "record"],
        ]
        assert peer.query(
            "SELECT oid, proallargtypes, proargmodes, pronargs, "
            "proretset, prorows, proisstrict, proparallel, pg_get_function_result(oid) "
            "FROM pg_catalog.pg_proc "
            "WHERE oid IN ('pg_catalog.pg_stat_get_wal_senders()'::regprocedure::oid, "
            "'pg_catalog.pg_get_replication_slots()'::regprocedure::oid) ORDER BY oid"
        ) == [
            ["3099", "{23,25,3220,3220,3220,3220,1186,1186,1186,23,25,1184}",
             "{" + ",".join(["o"] * 12) + "}", "0", "t", "10", "f", "r", "SETOF record"],
            ["3781", "{19,19,25,26,16,16,23,28,28,3220,3220,25,20,16,3220,1184,16,25,16,16,25}",
             "{" + ",".join(["o"] * 21) + "}", "0", "t", "10", "f", "s", "SETOF record"],
        ]
        for oid, signature, source, args, result, volatility, parallel, description in routines:
            assert peer.query(
                "SELECT oid, prosrc, proargtypes, prorettype, provolatile, proparallel, "
                "proisstrict, pg_function_is_visible(oid), obj_description(oid, 'pg_proc') "
                "FROM pg_catalog.pg_proc "
                f"WHERE oid = 'pg_catalog.{signature}'::regprocedure::oid"
            ) == [[str(oid), source, args, str(result), volatility, parallel, "t", "t", description]]
        assert peer.query(
            "SELECT pg_catalog.substr('abcd', 2), pg_catalog.substr('abcd', 2, 1), "
            "pg_catalog.substr('abcd'::bytea, 2), pg_catalog.substr('abcd'::bytea, 2, 1)"
        ) == [["bcd", "b", r"\x626364", r"\x62"]]
        assert peer.query("SELECT pg_catalog.pg_cancel_backend(NULL::integer)") == [[None]]
        assert peer.query(
            "SELECT pg_terminate_backend(NULL), pg_terminate_backend(NULL, 0), "
            "pg_terminate_backend(timeout => 0, pid => NULL), pg_terminate_backend(pid => NULL)"
        ) == [[None, None, None, None]]
        assert peer.query(
            "SELECT pronargdefaults, proargnames, pg_get_function_arguments(oid) "
            "FROM pg_catalog.pg_proc WHERE oid = 2096"
        ) == [["1", "{pid,timeout}", "pid integer, timeout bigint DEFAULT '0'::bigint"]]
        for sql, types, inputs in (
            ("SELECT pg_terminate_backend($1)", (23,), (None,)),
            ("SELECT pg_terminate_backend(timeout => $1, pid => $2)",
             (20, 23), (None, struct.pack("!i", 0))),
        ):
            metadata = cycle(peer, [parse(sql), frame(b"D", b"S\0")], parameter_description=True)
            assert metadata[0] == (b"t", struct.pack("!H" + "I" * len(types), len(types), *types)), metadata
            result = cycle(peer, [bind(inputs, (1,), (1,)), frame(b"E", bytes(5))])
            assert result == [(b"D", struct.pack("!Hi", 1, -1))], result
        for expression, expected in (
            ("pg_catalog.current_database()", "postgres"),
            ("CURRENT_CATALOG", "postgres"),
            ("pg_catalog.current_schema()", "public"),
            ("CURRENT_SCHEMA", "public"),
            ("CURRENT_ROLE", "postgres"),
            ("CURRENT_USER", "postgres"),
            ("SESSION_USER", "postgres"),
            ("USER", "postgres"),
        ):
            metadata = cycle(peer, [parse(f"SELECT {expression} AS name"), frame(b"D", b"S\0")])
            assert metadata == [(b"T", b"\0\1name\0" + struct.pack("!IhIhih", 0, 0, 19, 64, -1, 0))]
            assert peer.query(f"SELECT {expression}") == [[expected]]
        describe = frame(b"D", b"S\0")
        execute = frame(b"E", bytes(5))
        sql = "SELECT pg_catalog.current_schemas($1)"
        metadata = cycle(peer, [parse(sql), describe], parameter_description=True)
        assert metadata[0] == (b"t", struct.pack("!HI", 1, 16)), metadata
        assert metadata[1] == (b"T", b"\0\1current_schemas\0" +
                               struct.pack("!IhIhih", 0, 0, 1003, -1, -1, 0)), metadata
        assert peer.query("SELECT current_schemas(true), current_schemas(false), current_schemas(NULL)") == [
            ["{pg_catalog,public}", "{public}", None],
        ]
        elements = (b"pg_catalog", b"public")
        array = struct.pack("!iiiii", 1, 0, 19, len(elements), 1)
        array += b"".join(struct.pack("!i", len(value)) + value for value in elements)
        assert cycle(peer, [parse(sql), bind((b"\1",), (1,), (1,)), execute]) == [
            (b"D", struct.pack("!Hi", 1, len(array)) + array),
        ]
        peer.query("BEGIN")
        try:
            peer.query("SET LOCAL search_path TO public, missing_schema, pg_catalog, public")
            assert peer.query("SELECT current_schemas(true), current_schemas(false)") == [
                ["{public,pg_catalog}", "{public,pg_catalog}"],
            ]
            peer.query("SET LOCAL search_path TO ''")
            assert peer.query("SELECT CURRENT_SCHEMA, pg_catalog.current_schema()") == [[None, None]]
            assert peer.query("SELECT current_schemas(true), current_schemas(false)") == [
                ["{pg_catalog}", "{}"],
            ]
        finally:
            peer.query("ROLLBACK")
        peer.query("CREATE TABLE column_description_probe (id integer)")
        try:
            assert peer.query(
                "SELECT pg_catalog.col_description('column_description_probe'::regclass, 1)"
            ) == [[None]]
        finally:
            peer.query("DROP TABLE column_description_probe")
        peer.query("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
        try:
            snapshot = peer.query("SELECT pg_catalog.pg_export_snapshot()")
            assert len(snapshot) == 1 and len(snapshot[0]) == 1 and snapshot[0][0], snapshot
        finally:
            peer.query("ROLLBACK")
        peer.query("CREATE SEQUENCE sequence_signature_probe")
        try:
            assert peer.query("SELECT nextval('sequence_signature_probe')") == [["1"]]
            assert peer.query("SELECT nextval('sequence_signature_probe'::text)") == [["2"]]
            assert peer.query(
                "SELECT nextval(oid::regclass) FROM pg_class WHERE relname = 'sequence_signature_probe'"
            ) == [["3"]]
            assert peer.query("SELECT currval('sequence_signature_probe'::regclass)") == [["3"]]
            assert peer.query("SELECT setval('sequence_signature_probe'::regclass, 19, false)") == [["19"]]
            assert peer.query("SELECT nextval('sequence_signature_probe'::regclass)") == [["19"]]
            statement = b"sequence_parameter"
            messages = cycle(peer, [parse("SELECT currval($1)", name=statement),
                                    frame(b"D", b"S" + statement + b"\0")],
                             parameter_description=True)
            assert messages[0] == (b"t", struct.pack("!HI", 1, 2205)), messages
            assert cycle(peer, [bind((b"sequence_signature_probe",), statement=statement),
                                frame(b"E", bytes(5))]) == [(b"D", struct.pack("!Hi2s", 1, 2, b"19"))]
            [[sequence_oid]] = peer.query("SELECT 'sequence_signature_probe'::regclass::oid")
            assert peer.query(f"SELECT currval('{sequence_oid}')") == [["19"]]
            binary_oid = struct.pack("!I", int(sequence_oid))
            for arguments, parameter_oids, values, expected, next_value in (
                ("$1, $2", (2205, 20), (binary_oid, struct.pack("!q", 30)), 30, "31"),
                ("$1, $2, $3", (2205, 20, 16),
                 (binary_oid, struct.pack("!q", 40), b"\x00"), 40, "40"),
            ):
                messages = cycle(peer, [parse(f"SELECT setval({arguments})"), frame(b"D", b"S\x00")],
                                 parameter_description=True)
                assert messages[0] == (b"t", struct.pack("!H", len(parameter_oids)) +
                                       b"".join(struct.pack("!I", oid) for oid in parameter_oids)), messages
                assert cycle(peer, [bind(values, formats=(1,), results=(1,)),
                                    frame(b"E", bytes(5))]) == [(b"D", struct.pack("!Hiq", 1, 8, expected))]
                assert peer.query("SELECT nextval('sequence_signature_probe')") == [[next_value]]
            assert cycle(peer, [parse("SELECT nextval('pg_catalog.pg_class'::regclass)"),
                                bind(()), frame(b"E", bytes(5))]) == [(b"E", "42809")]
        finally:
            peer.query("DROP SEQUENCE sequence_signature_probe")
        peer.query("CREATE SEQUENCE sequence_signature_probe START WITH 50")
        try:
            assert cycle(peer, [parse(f"SELECT nextval('{sequence_oid}')"),
                                bind(()), frame(b"E", bytes(5))]) == [(b"E", "XX000")]
            assert peer.query("SELECT nextval('sequence_signature_probe'::text)") == [["50"]]
        finally:
            peer.query("DROP SEQUENCE sequence_signature_probe")


def verify_replica_identity_index(peers):
    for peer in peers:
        peer.query("CREATE TABLE p12_replica_identity (id int PRIMARY KEY)")
        peer.query("CREATE TABLE p12_no_replica_identity (id int)")
        assert peer.query(
            "SELECT procost = 10::real, proretset FROM pg_catalog.pg_proc WHERE oid=6120"
        ) == [["t", "f"]]
        assert peer.query(
            "SELECT pg_get_replica_identity_index('p12_replica_identity'), "
            "pg_get_replica_identity_index('p12_no_replica_identity'), "
            "pg_get_replica_identity_index(NULL), pg_get_replica_identity_index(1259)"
        ) == [["p12_replica_identity_pkey", None, None, None]]
        relation_oid, index_oid = map(int, peer.query(
            "SELECT 'p12_replica_identity'::regclass::oid, 'p12_replica_identity_pkey'::regclass::oid"
        )[0])
        assert peer.query(
            "SELECT i.indkey, i.indnkeyatts FROM pg_catalog.pg_index i "
            f"WHERE i.indexrelid = pg_catalog.pg_get_replica_identity_index({relation_oid}) "
            "AND i.indisprimary AND i.indisvalid"
        ) == [["1", "1"]]
        messages = cycle(peer, [
            parse("SELECT pg_catalog.pg_get_replica_identity_index($1)"),
            frame(b'D', b'S\0'),
            bind([struct.pack("!I", relation_oid)], [1], [1]),
            frame(b'E', b'\0' + struct.pack("!I", 0)),
        ], parameter_description=True)
        assert (b't', struct.pack("!HI", 1, 2205)) in messages, messages
        assert (b'D', struct.pack("!HiI", 1, 4, index_oid)) in messages, messages
        for argument, state, message in (
            ("'p12_replica_identity_pkey'", "42809", 'cannot open relation "p12_replica_identity_pkey"'),
            ("4294967294::oid", "XX000", "could not open relation with OID 4294967294"),
        ):
            messages = cycle(peer, [parse(f"SELECT pg_get_replica_identity_index({argument})"),
                                    bind(), frame(b'E', b'\0' + struct.pack("!I", 0))], with_message=True)
            assert messages == [(b'E', state, message)], messages
        peer.query("DROP TABLE p12_replica_identity, p12_no_replica_identity")


def verify_regclass_view_dependencies(peers):
    for peer in peers:
        peer.query("CREATE TABLE p12_identity_base (id int PRIMARY KEY)")
        peer.query(
            "CREATE VIEW p12_identity_explicit AS SELECT "
            "pg_get_replica_identity_index('p12_identity_base'::regclass) AS identity_key"
        )
        peer.query(
            "CREATE VIEW p12_identity_inferred AS SELECT "
            "pg_get_replica_identity_index('p12_identity_base') AS identity_key"
        )
        peer.query(
            "CREATE FUNCTION public.pg_get_replica_identity_index(regclass) RETURNS regclass "
            "LANGUAGE SQL IMMUTABLE AS 'SELECT 1259::oid::regclass'"
        )
        try:
            peer.query("SET search_path=public,pg_catalog")
            assert peer.query(
                "SELECT pg_get_replica_identity_index('p12_identity_base'), "
                "pg_catalog.pg_get_replica_identity_index('p12_identity_base')"
            ) == [["pg_class", "p12_identity_base_pkey"]]
            for view in ("p12_identity_explicit", "p12_identity_inferred"):
                assert peer.query(f"SELECT identity_key FROM {view}") == [["p12_identity_base_pkey"]]
                [[definition]] = peer.query(f"SELECT pg_get_viewdef('{view}'::regclass, true)")
                assert peer.query(definition) == [["p12_identity_base_pkey"]]
            try:
                peer.query("DROP TABLE p12_identity_base")
            except WireError as error:
                assert error.sqlstate == "2BP01", error
            else:
                raise AssertionError("DROP TABLE removed a relation used by a regclass view literal")
            peer.query("DROP TABLE p12_identity_base CASCADE")
            assert peer.query(
                "SELECT to_regclass('p12_identity_explicit'), to_regclass('p12_identity_inferred')"
            ) == [[None, None]]
        finally:
            peer.query("RESET search_path")
            peer.query("DROP FUNCTION public.pg_get_replica_identity_index(regclass)")
        peer.query("CREATE SEQUENCE p12_identity_sequence")
        peer.query("CREATE VIEW p12_identity_sequence_view AS SELECT 'p12_identity_sequence'::regclass AS target")
        assert peer.query("SELECT target FROM p12_identity_sequence_view") == [["p12_identity_sequence"]]
        peer.query("DROP SEQUENCE p12_identity_sequence CASCADE")
        assert peer.query("SELECT to_regclass('p12_identity_sequence_view')") == [[None]]


def verify_regclass_sequence_defaults(peers):
    for peer in peers:
        peer.query("CREATE SEQUENCE p12_default_sequence")
        peer.query(
            "CREATE FUNCTION p12_sequence_default(s regclass DEFAULT 'p12_default_sequence'::regclass) "
            "RETURNS regclass LANGUAGE SQL AS 'SELECT s'"
        )
        peer.query(
            "CREATE TABLE p12_sequence_default_table ("
            "s bigint DEFAULT 'p12_default_sequence'::regclass::oid::bigint)"
        )
        assert peer.query("SELECT p12_sequence_default()") == [["p12_default_sequence"]]
        assert peer.query(
            "INSERT INTO p12_sequence_default_table(s) VALUES (DEFAULT) RETURNING s"
        ) == peer.query("SELECT 'p12_default_sequence'::regclass::oid")
        try:
            peer.query("DROP SEQUENCE p12_default_sequence")
        except WireError as error:
            assert error.sqlstate == "2BP01", error
        else:
            raise AssertionError("DROP SEQUENCE removed a sequence referenced by stored defaults")
        peer.query("DROP SEQUENCE p12_default_sequence CASCADE")
        assert peer.query("SELECT proname FROM pg_proc WHERE proname='p12_sequence_default'") == []
        assert peer.query(
            "INSERT INTO p12_sequence_default_table(s) VALUES (DEFAULT) RETURNING s"
        ) == [[None]]
        peer.query("DROP TABLE p12_sequence_default_table")


def verify_missing_sequence_oid_defaults(peers):
    for peer in peers:
        for expression in ("'4294967294'::regclass", "4294967294::regclass"):
            peer.query(f"CREATE TABLE p12_missing_sequence (x bigint DEFAULT nextval({expression}))")
            assert peer.query("INSERT INTO p12_missing_sequence VALUES (10) RETURNING x") == [["10"]]
            try:
                peer.query("INSERT INTO p12_missing_sequence VALUES (DEFAULT)")
            except WireError as error:
                assert error.sqlstate == "XX000", error
                assert error.fields["M"] == "could not open relation with OID 4294967294", error
            else:
                raise AssertionError("evaluated a default that opens a missing sequence OID")
            peer.query("DROP TABLE p12_missing_sequence")


def verify_unary_minus_resolution(peers):
    for peer in peers:
        for operand, state, message in (
            ("$1", "42725", "operator is not unique: - unknown"),
            ("'2'", "42725", "operator is not unique: - unknown"),
            ("NULL", "42725", "operator is not unique: - unknown"),
            ("true", "42883", "operator does not exist: - boolean"),
            ("'2'::text", "42883", "operator does not exist: - text"),
            ("1::oid", "42883", "operator does not exist: - oid"),
            ("B'1'", "42883", "operator does not exist: - bit"),
        ):
            messages = cycle(peer, [parse(f"SELECT -{operand}")], with_message=True)
            assert messages == [(b'E', state, message)], messages
        for oid, type_name in ((16, "boolean"), (25, "text"), (26, "oid"), (1560, "bit")):
            messages = cycle(peer, [parse("SELECT -$1", (oid,))], with_message=True)
            assert messages == [(b'E', "42883", f"operator does not exist: - {type_name}")], messages
        for oid, input_value, result in (
            (21, struct.pack("!h", 7), struct.pack("!h", -7)),
            (23, struct.pack("!i", 7), struct.pack("!i", -7)),
            (20, struct.pack("!q", 7), struct.pack("!q", -7)),
            (700, struct.pack("!f", 1.5), struct.pack("!f", -1.5)),
            (701, struct.pack("!d", 1.5), struct.pack("!d", -1.5)),
            (701, struct.pack("!d", 0.0), struct.pack("!d", -0.0)),
            (1186, struct.pack("!qii", 4, 3, 2), struct.pack("!qii", -4, -3, -2)),
            (1186, struct.pack("!qii", 2**63 - 1, 2**31 - 1, 2**31 - 1),
             struct.pack("!qii", -(2**63), -(2**31), -(2**31))),
        ):
            messages = cycle(peer, [
                parse("SELECT -$1", (oid,)), frame(b'D', b'S\0'),
                bind([input_value], [1], [1]), frame(b'E', b'\0' + struct.pack("!I", 0)),
            ], parameter_description=True)
            assert (b't', struct.pack("!HI", 1, oid)) in messages, messages
            assert (b'D', struct.pack("!Hi", 1, len(result)) + result) in messages, messages
        for oid, input_value, state, message in (
            (21, struct.pack("!h", -(2**15)), "22003", "smallint out of range"),
            (23, struct.pack("!i", -(2**31)), "22003", "integer out of range"),
            (20, struct.pack("!q", -(2**63)), "22003", "bigint out of range"),
            (1186, struct.pack("!qii", -(2**63), 0, 0), "22008", "interval out of range"),
            (1186, struct.pack("!qii", 0, -(2**31), 0), "22008", "interval out of range"),
            (1186, struct.pack("!qii", 0, 0, -(2**31)), "22008", "interval out of range"),
        ):
            messages = cycle(peer, [
                parse("SELECT -$1", (oid,)), bind([input_value], [1], [1]),
                frame(b'E', b'\0' + struct.pack("!I", 0)),
            ], with_message=True)
            assert messages == [(b'E', state, message)], messages
        assert peer.query("SELECT -('1.50'::numeric)") == [["-1.50"]]


def verify_bigint_arithmetic_overflow(peers):
    for peer in peers:
        for expression, value in (
            ("$1 + 1", 2**63 - 1), ("$1 - 1", -(2**63)),
            ("$1 * 2", 2**63 - 1), ("$1 / -1", -(2**63)),
        ):
            messages = cycle(peer, [
                parse(f"SELECT {expression}", (20,)), bind([struct.pack("!q", value)], [1], [1]),
                frame(b'E', b'\0' + struct.pack("!I", 0)),
            ], with_message=True)
            assert messages == [(b'E', "22003", "bigint out of range")], messages


def verify_oidvector_comparisons(peers):
    for peer in peers:
        assert peer.query(
            "SELECT '90'::oidvector < '1 2'::oidvector, "
            "'90'::oidvector::oid[] < '1 2'::oidvector::oid[], "
            "'1 1'::oidvector < '1 2'::oidvector, "
            "'2'::int2vector < '1 2'::int2vector"
        ) == [["t", "f", "t", "f"]]
        assert peer.query(
            "SELECT v FROM (VALUES ('1 2'::oidvector), ('90'::oidvector), "
            "('1 1'::oidvector)) AS ordered(v) ORDER BY v"
        ) == [["90"], ["1 1"], ["1 2"]]
        binary_vector = struct.pack("!iiIiiiI", 1, 0, 26, 1, 0, 4, 90)
        for value, input_format in ((b"90", 0), (binary_vector, 1)):
            messages = cycle(peer, [
                parse("SELECT $1 < '1 2'::oidvector"), frame(b'D', b'S\0'),
                bind([value], [input_format], [1]), frame(b'E', b'\0' + struct.pack("!I", 0)),
            ], parameter_description=True)
            assert (b't', struct.pack("!HI", 1, 30)) in messages, messages
            assert (b'D', struct.pack("!HiB", 1, 1, 1)) in messages, messages
        assert peer.query(
            "SELECT proargtypes < '1 2'::oidvector FROM pg_proc WHERE oid=6120"
        ) == [["t"]]
        messages = cycle(peer, [
            parse("SELECT '1 2'::oidvector = '[0:1]={1,2}'::oid[]")
        ], with_message=True)
        assert messages == [(b'E', "42883", "operator does not exist: oidvector = oid[]")], messages
        peer.query("SET work_mem = '64kB'")
        try:
            query = (
                "SELECT CASE WHEN x % 2 = 0 THEN '90'::oidvector ELSE '1 2'::oidvector END AS v "
                "FROM generate_series(1, 3000) AS g(x) ORDER BY v"
            )
            plan = peer.query("EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF) " + query)
            assert any("Sort Method: external merge" in line for [line] in plan), plan
            assert peer.query(query) == [["90"]] * 1500 + [["1 2"]] * 1500
        finally:
            peer.query("RESET work_mem")


def verify_binary_array_header_diagnostics(peers):
    for peer in peers:
        for array_oid, element_oid, element_name in (
            (1000, 16, "boolean"), (30, 26, "oid"), (22, 21, "smallint"),
        ):
            for value, state, message in (
                (struct.pack("!iiI", 7, 0, element_oid), "54000",
                 "number of array dimensions (7) exceeds the maximum allowed (6)"),
                (struct.pack("!iiI", 1, 2, element_oid), "22P03", "invalid array flags"),
                (struct.pack("!iiIii", 1, 0, 23, 0, 1), "42804",
                 f"binary data has array element type 23 (integer) instead of expected "
                 f"{element_oid} ({element_name})"),
            ):
                messages = cycle(peer, [
                    parse("SELECT $1", (array_oid,)), bind([value], [1], [1]),
                    frame(b'E', b'\0' + struct.pack("!I", 0)),
                ], with_message=True)
                assert messages == [(b'E', state, message)], messages
        for vector_oid, element_oid, name in ((30, 26, "oidvector"), (22, 21, "int2vector")):
            for empty in (struct.pack("!iiI", 0, 0, element_oid),
                          struct.pack("!iiIii", 1, 0, element_oid, 0, 0)):
                messages = cycle(peer, [
                    parse("SELECT $1", (vector_oid,)), bind([empty], [1], [1]),
                    frame(b'E', b'\0' + struct.pack("!I", 0)),
                ], with_message=True)
                assert messages == [(b'E', "22P03", f"invalid {name} data")], messages
        # Array element OIDs outside the bootstrap range are not stable.
        foreign_header = struct.pack("!iiIiiiB", 1, 0, 40000, 1, 1, 1, 1)
        messages = cycle(peer, [
            parse("SELECT $1", (1000,)), bind([foreign_header], [1]),
            frame(b'E', b'\0' + struct.pack("!I", 0)),
        ])
        assert (b'D', struct.pack("!Hi", 1, 3) + b"{t}") in messages, messages


def verify_binary_array_element_diagnostics(peers):
    for peer in peers:
        for array_oid, element_oid, element in (
            (1005, 21, struct.pack("!h", 7)),
            (22, 21, struct.pack("!h", 7)),
            (30, 26, struct.pack("!I", 7)),
            (1182, 1082, struct.pack("!i", 7)),
            (1231, 1700, struct.pack("!HHHHH", 1, 0, 0, 0, 7)),
            (1561, 1560, struct.pack("!IB", 1, 128)),
        ):
            for value, error in (
                (element[:-1], (b'E', "08P01", "insufficient data left in message")),
                (element + b'\0', (b'E', "22P03", "improper binary format in array element 2")),
            ):
                bounds = 0 if array_oid in (22, 30) else 1
                binary = (struct.pack("!iiIiii", 1, 0, element_oid, 2, bounds, len(element))
                          + element + struct.pack("!i", len(value)) + value)
                messages = cycle(peer, [
                    parse("SELECT $1", (array_oid,)), bind([binary], [1]),
                    frame(b'E', b'\0' + struct.pack("!I", 0)),
                ], with_message=True)
                assert messages == [error], messages
        messages = cycle(peer, [
            parse("SELECT $1", (21,)), bind([struct.pack("!h", 7) + b'\0'], [1]),
            frame(b'E', b'\0' + struct.pack("!I", 0)),
        ], with_message=True)
        assert messages == [(b'E', "22P03", "incorrect binary data format in bind parameter 1")], messages


def verify_scalar_array_aggregate_types(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            """SELECT pg_typeof(array_agg(i)), array_agg(DISTINCT i ORDER BY i),
                      pg_typeof(array_agg(i::bigint)), array_agg(i::bigint ORDER BY i DESC NULLS LAST)
               FROM (VALUES (7),(NULL),(3),(7)) v(i)"""
        ) == [["integer[]", "{3,7,NULL}", "bigint[]", "{7,7,3,NULL}"]]
        assert peer.query(
            """SELECT pg_typeof(array_agg(x)), array_agg(x ORDER BY ord)
               FROM (VALUES (1,inet '127.0.0.1'),(2,inet '::1')) v(ord,x)"""
        ) == [["inet[]", "{127.0.0.1,::1}"]]
        assert peer.query(
            "SELECT pg_typeof(array_agg(x)), array_agg(x) FROM (SELECT NULL::varchar(127) AS x WHERE false) v"
        ) == [["character varying[]", None]]

        peer.query("SET work_mem = '64kB'")
        try:
            request = [
                parse("SELECT array_agg(i + $1 ORDER BY i DESC) FROM generate_series(1,4096) v(i)"),
                bind([struct.pack("!i", 10)], [1], [1]), execute,
            ]
            response = cycle(peer, request)
            value = struct.pack("!iiIii", 1, 0, 23, 4096, 1)
            value += b"".join(struct.pack("!ii", 4, i + 10) for i in range(4096, 0, -1))
            assert response == [(b"D", struct.pack("!Hi", 1, len(value)) + value)]
            peer.query("SET temp_file_limit = 0")
            assert cycle(peer, request) == [(b"E", "53400")]
        finally:
            peer.query("RESET temp_file_limit")
            peer.query("RESET work_mem")


def verify_array_input_aggregate(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query("""
            SELECT 'array_agg(anyarray)'::regprocedure::oid,
                   'array_agg(anynonarray)'::regprocedure::oid,
                   pg_typeof(array_agg(x)), array_agg(x ORDER BY ord DESC)
            FROM (VALUES (1,'[-2:-1]={10,NULL}'::integer[]),
                         (2,'[-2:-1]={30,40}'::integer[])) v(ord,x)
        """) == [["4053", "2335", "integer[]", "[1:2][-2:-1]={{30,40},{10,NULL}}"]]
        assert peer.query("""
            SELECT array_agg(DISTINCT x ORDER BY x)
            FROM (VALUES (ARRAY[1,2]), (ARRAY[1,2]), (ARRAY[3,4])) v(x)
        """) == [["{{1,2},{3,4}}"]]
        assert peer.query(
            "SELECT array_agg(x) FROM (SELECT NULL::integer[] AS x WHERE false) v"
        ) == [[None]]
        assert peer.query(
            """SELECT array_agg(ARRAY[i,i+1]) OVER(ORDER BY i),
                      array_agg(ARRAY[i]) OVER(ORDER BY i ROWS BETWEEN CURRENT ROW AND CURRENT ROW)
               FROM generate_series(1,3) s(i) ORDER BY i"""
        ) == [["{{1,2}}", "{{1}}"], ["{{1,2},{2,3}}", "{{2}}"], ["{{1,2},{2,3},{3,4}}", "{{3}}"]]
        assert peer.query(
            """SELECT pg_typeof(array_agg('1 2'::int2vector)),
                      array_agg('1 2'::int2vector)::smallint[],
                      pg_typeof(array_agg('1 2'::oidvector)),
                      array_agg('1 2'::oidvector)::oid[]"""
        ) == [["int2vector", "[1:1][0:1]={{1,2}}", "oidvector", "[1:1][0:1]={{1,2}}"]]
        for vector_type in ("int2vector", "oidvector"):
            result = cycle(peer, [parse(f"SELECT array_agg('1 2'::{vector_type})"),
                                  bind(), execute], with_message=True)
            assert result == [(b"E", "42804", f"array is not a valid {vector_type}")], result
        for rows, state, message in (
            ("(NULL::integer[])", "22004", "cannot accumulate null arrays"),
            ("(ARRAY[]::integer[])", "2202E", "cannot accumulate empty arrays"),
            ("(ARRAY[1]),(ARRAY[]::integer[])", "2202E",
             "cannot accumulate arrays of different dimensionality"),
            ("(ARRAY[1]),(ARRAY[1,2])", "2202E",
             "cannot accumulate arrays of different dimensionality"),
            ("(ARRAY[1]),('[2:2]={1}'::integer[])", "2202E",
             "cannot accumulate arrays of different dimensionality"),
            ("('[1:1][1:1][1:1][1:1][1:1][1:1]={{{{{{1}}}}}}'::integer[])", "54000",
             "number of array dimensions (7) exceeds the maximum allowed (6)"),
        ):
            result = cycle(peer, [parse(f"SELECT array_agg(x) FROM (VALUES {rows}) v(x)"),
                                  bind(), execute], with_message=True)
            assert result == [(b"E", state, message)], (rows, result)

        peer.query("SET work_mem = '64kB'")
        try:
            request = [
                parse("SELECT array_agg(ARRAY[i,$1] ORDER BY i DESC) FROM generate_series(1,2048) v(i)"),
                bind([struct.pack("!i", 10)], [1], [1]), execute,
            ]
            expected = struct.pack("!iiIiiii", 2, 0, 23, 2048, 1, 2, 1)
            expected += b"".join(struct.pack("!iiii", 4, i, 4, 10) for i in range(2048, 0, -1))
            assert cycle(peer, request) == [(b"D", struct.pack("!Hi", 1, len(expected)) + expected)]
            overlap = [
                parse("SELECT array_agg(ARRAY[i,$1] ORDER BY i*7919%2048) "
                      "FROM generate_series(1,2048) v(i)"),
                bind([struct.pack("!i", 10)], [1], [1]), execute,
            ]
            expected = struct.pack("!iiIiiii", 2, 0, 23, 2048, 1, 2, 1)
            indices = sorted(range(1, 2049), key=lambda i: i * 7919 % 2048)
            expected += b"".join(struct.pack("!iiii", 4, i, 4, 10) for i in indices)
            assert cycle(peer, overlap) == [(b"D", struct.pack("!Hi", 1, len(expected)) + expected)]
            assert peer.query("""
                SELECT i, array_dims(a), a[1][1], a[i][2]
                FROM (SELECT i, array_agg(ARRAY[i,i+1]) OVER(ORDER BY i) AS a
                      FROM generate_series(1,1500) v(i)) w
                WHERE i IN (1,1500) ORDER BY i
            """) == [["1", "[1:1][1:2]", "1", "2"], ["1500", "[1:1500][1:2]", "1", "1501"]]
            peer.query("SET temp_file_limit = 0")
            assert cycle(peer, request) == [(b"E", "53400")]
        finally:
            peer.query("RESET temp_file_limit")
            peer.query("RESET work_mem")
        peer.query(
            "CREATE FUNCTION public.array_agg(integer[]) RETURNS text LANGUAGE SQL AS 'SELECT $1::text'"
        )
        try:
            assert peer.query("SELECT array_agg(ARRAY[2,3]), pg_catalog.array_agg(ARRAY[2,3])") == [
                ["{2,3}", "{{2,3}}"]
            ]
        finally:
            peer.query("DROP FUNCTION public.array_agg(integer[])")


def verify_temporal_cast_indexes(peers):
    names = []
    for peer in peers:
        peer.query("BEGIN")
        try:
            peer.query("CREATE TABLE temporal_cast_index (span interval, instant timestamptz)")
            peer.query("CREATE INDEX temporal_cast_time_idx ON temporal_cast_index ((span::time))")
            names.append(peer.query(
                "SELECT attname FROM pg_attribute "
                "WHERE attrelid = 'temporal_cast_time_idx'::regclass AND attnum = 1"
            ))
            result = cycle(peer, [
                parse("CREATE INDEX temporal_cast_timetz_idx ON temporal_cast_index ((instant::timetz))"),
                bind(), frame(b"E", bytes(5)),
            ])
            assert result == [(b"E", "42P17")], result
        finally:
            peer.query("ROLLBACK")
    assert names == [[["time_span"]]] * len(peers), names


def verify_integer_sum_transitions(peers):
    execute = frame(b"E", bytes(5))
    statement = b"integer_sum_expression"
    for peer in peers:
        assert peer.query(
            "SELECT int2_sum(NULL, 4::smallint), int4_sum(42::bigint, NULL), "
            "int4_sum(NULL, NULL), int2_sum(42::bigint, -4::smallint), "
            "'int2_sum(bigint,smallint)'::regprocedure::oid, "
            "'int4_sum(bigint,integer)'::regprocedure::oid"
        ) == [["4", "42", None, "38", "1840", "1841"]]
        for expression in (
            "int4_sum(9223372036854775807::bigint, 1)",
            "int2_sum('-9223372036854775808'::bigint, '-1'::smallint)",
        ):
            assert cycle(peer, [parse(f"SELECT {expression}"), bind(), execute]) == [
                (b"E", "22003")
            ]
        assert peer.query(
            "SELECT sum(i::integer), sum(i::smallint), sum(i::bigint) "
            "FROM (VALUES (7),(-10),(NULL)) v(i)"
        ) == [["-3", "-3", "-3"]]
        assert cycle(peer, [parse(
            "SELECT sum((i + $1)::bigint) FROM (VALUES (7),(-10),(NULL)) v(i)",
            (23,), name=statement,
        )]) == []
        for value, expected in ((2, b"1"), (-5, b"-13"), (None, None)):
            payload = struct.pack("!i", value) if value is not None else None
            row = (struct.pack("!Hi", 1, -1) if expected is None
                   else struct.pack("!Hi", 1, len(expected)) + expected)
            assert cycle(peer, [bind((payload,), (1,), statement=statement), execute]) == [(b"D", row)]
        overflow = struct.pack("!i", 2147483647)
        assert cycle(peer, [bind((overflow,), (1,), statement=statement), execute]) == [(b"E", "22003")]
        assert cycle(peer, [frame(b"C", b"S" + statement + b"\0")]) == []


def verify_soft_routine_lookup(peers):
    for peer in peers:
        assert peer.query(
            "SELECT oid, proname, proargtypes, prorettype, provolatile, proisstrict, "
            "obj_description(oid, 'pg_proc') FROM pg_proc WHERE oid IN (3479,3494) ORDER BY oid"
        ) == [
            ["3479", "to_regprocedure", "25", "2202", "s", "t", "convert proname to regprocedure"],
            ["3494", "to_regproc", "25", "24", "s", "t", "convert proname to regproc"],
        ]
        assert peer.query(
            "SELECT to_regproc('abs'), to_regprocedure('abs(integer)'), to_regproc(''), "
            "to_regprocedure('abs('), to_regprocedure('abs(no_such_type)'), "
            "to_regproc('missing.abs'), to_regproc('4294967296'), "
            "to_regproc('1259')::oid, to_regprocedure('-')::oid, to_regprocedure(NULL)"
        ) == [[None, "abs(integer)", None, None, None, None, None, "1259", "0", None]]
        assert peer.query(
            "SELECT to_regprocedure('abs(integer,)'), to_regprocedure('abs(,integer)'), "
            "to_regprocedure('abs(numeric(9,2)'), to_regprocedure('abs(numeric(9,2))')"
        ) == [[None, None, None, "abs(numeric)"]]
        for spelling in (
            "abs(integer blah)", "abs(varchar(-1))", "abs(numeric(1 +))",
            "abs(missing_type extra)", "abs(integer) numeric(1)", "abs(anyelement[] trailing)",
        ):
            messages = cycle(peer, [
                parse(f"SELECT to_regprocedure('{spelling}')"), bind(),
                frame(b'E', b'\0' + struct.pack("!I", 0)),
            ])
            assert messages == [(b'E', "42601")], messages
        assert peer.query("SELECT to_regprocedure('abs(anyelement[])')") == [[None]]
        assert peer.query(
            """SELECT 7::"postgres".pg_catalog.int4,
                      to_regtype('postgres.pg_catalog.int4[]')::oid,
                      to_regtype('postgres.pg_catalog."any"')::oid,
                      to_regtype('postgres.no_such_schema.int4')"""
        ) == [["7", "1007", "2276", None]]
        peer.query(
            'CREATE FUNCTION postgres.public."P12 Qualified"(postgres.pg_catalog.int4) '
            "RETURNS postgres.pg_catalog.int8 LANGUAGE SQL AS 'SELECT $1::bigint'"
        )
        try:
            assert peer.query(
                """SELECT "postgres".public."P12 Qualified"(7),
                          pg_typeof(postgres.public."P12 Qualified"(7))"""
            ) == [
                ["7", "bigint"]
            ]
            assert peer.query(
                'SELECT * FROM postgres.public."P12 Qualified"(7)'
            ) == [["7"]]
            assert peer.query(
                "SELECT * FROM postgres.pg_catalog.generate_series(1,2)"
            ) == [["1"], ["2"]]
        finally:
            peer.query('DROP FUNCTION postgres.public."P12 Qualified"(integer)')
        for expression, error in (
            ("7::other.pg_catalog.int4", "0A000"),
            ("to_regtype('other.pg_catalog.int4')", "0A000"),
            ("to_regtype('a.b.c.int4')", "42601"),
            ("other.pg_catalog.lower('A')", "0A000"),
            ("a.b.c.lower('A')", "42601"),
        ):
            result = cycle(peer, [parse(f"SELECT {expression}"), bind(), frame(b'E', bytes(5))])
            assert result == [(b'E', error)], result
        assert cycle(peer, [parse("SELECT * FROM other.pg_catalog.generate_series(1,2)")]) == [
            (b'E', "0A000")
        ]
        assert peer.query(
            """SELECT to_regprocedure('lower("postgres".pg_catalog.text)')::oid,
                      to_regprocedure('pg_typeof(postgres.pg_catalog."any")')::oid,
                      to_regprocedure('lower(postgres.pg_catalog.varchar(127))'),
                      to_regprocedure('lower(postgres.pg_catalog.text[])')"""
        ) == [["870", "1619", None, None]]
        for identity, state, message in (
            ("lower(other.pg_catalog.text)", "0A000",
             "cross-database references are not implemented: other.pg_catalog.text"),
            ("lower(a.b.c.text)", "42601",
             "improper qualified name (too many dotted names): a.b.c.text"),
        ):
            result = cycle(peer, [parse("SELECT to_regprocedure($1)"), bind([identity.encode()]),
                                  frame(b'E', bytes(5))], with_message=True)
            assert result == [(b'E', state, message)], result
        for function, result_type in (("to_regproc", 24), ("to_regprocedure", 2202)):
            suffix = "(text)" if function == "to_regprocedure" else ""
            target = '"postgres".pg_catalog.to_regprocedure' + suffix
            messages = cycle(peer, [
                parse(f"SELECT pg_catalog.{function}($1)"), frame(b'D', b'S\0'),
                bind([target.encode()], [0], [1]), frame(b'E', b'\0' + struct.pack("!I", 0)),
            ], parameter_description=True)
            assert (b't', struct.pack("!HI", 1, 25)) in messages, messages
            [description] = [body for kind, body in messages if kind == b'T']
            type_offset = description.index(b'\0', 2) + 1 + 6
            assert struct.unpack_from("!I", description, type_offset)[0] == result_type, messages
            assert (b'D', struct.pack("!HiI", 1, 4, 3479)) in messages, messages
            for identity, state, message in (
                ("other.pg_catalog.to_regprocedure", "0A000",
                 "cross-database references are not implemented: other.pg_catalog.to_regprocedure"),
                ("a.b.c.to_regprocedure", "42601",
                 "improper qualified name (too many dotted names): a.b.c.to_regprocedure"),
            ):
                response = cycle(peer, [
                    bind([(identity + suffix).encode()]), frame(b'E', bytes(5)),
                ], with_message=True)
                assert response == [(b'E', state, message)], response
        peer.query("CREATE FUNCTION p12_soft_lookup(integer) RETURNS integer LANGUAGE SQL AS 'SELECT $1'")
        assert peer.query("SELECT to_regproc('p12_soft_lookup')") == [["p12_soft_lookup"]]
        peer.query("CREATE FUNCTION p12_soft_lookup(bigint) RETURNS bigint LANGUAGE SQL AS 'SELECT $1'")
        assert peer.query(
            "SELECT to_regproc('p12_soft_lookup'), to_regprocedure('public.p12_soft_lookup(bigint)')"
        ) == [[None, "p12_soft_lookup(bigint)"]]
        peer.query("DROP FUNCTION p12_soft_lookup(integer), p12_soft_lookup(bigint)")
        assert peer.query("SELECT to_regprocedure('p12_soft_lookup(bigint)')") == [[None]]
        peer.query('CREATE FUNCTION "P12 Soft"() RETURNS integer LANGUAGE SQL AS \'SELECT 1\'')
        assert peer.query(
            """SELECT 'postgres.public."P12 Soft"'::regproc,
                      'postgres.public."P12 Soft"()'::regprocedure,
                      to_regprocedure('postgres.no_such_schema."P12 Soft"()')"""
        ) == [['"P12 Soft"', '"P12 Soft"()', None]]
        peer.query('DROP FUNCTION "P12 Soft"()')


def verify_soft_namespace_lookup(peers):
    for peer in peers:
        assert peer.query(
            "SELECT oid, proname, proargtypes, prorettype, provolatile, proisstrict, "
            "obj_description(oid, 'pg_proc') FROM pg_proc WHERE oid=4086"
        ) == [["4086", "to_regnamespace", "25", "4089", "s", "t",
               "convert namespace name to regnamespace"]]
        assert peer.query(
            """SELECT to_regnamespace('public')::oid, to_regnamespace('"pg_catalog"')::oid,
                      to_regnamespace('public.pg_catalog'), to_regnamespace('missing'),
                      to_regnamespace('4294967296'), to_regnamespace(''), to_regnamespace(NULL),
                      to_regnamespace('-')::oid, to_regnamespace('2200')"""
        ) == [["2200", "11", None, None, None, None, None, "0", "public"]]
        messages = cycle(peer, [
            parse("SELECT pg_catalog.to_regnamespace($1)"), frame(b'D', b'S\0'),
            bind([b"pg_catalog"], [1], [1]), frame(b'E', b'\0' + struct.pack("!I", 0)),
        ], parameter_description=True)
        assert (b't', struct.pack("!HI", 1, 25)) in messages, messages
        assert (b'D', struct.pack("!HiI", 1, 4, 11)) in messages, messages


def verify_oid_function_syntax(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            """SELECT oid('-1'), pg_catalog.oid('-1'::text), oid(-1),
                      oid('0xFFFFFFFF'), pg_catalog.oid(4294967295::bigint)"""
        ) == [["4294967295"] * 5]
        for expression, message in (
            ("oid('4294967296')", 'value "4294967296" is out of range for type oid'),
            ("oid((-1)::smallint)", "OID out of range"),
            ("oid((-1)::bigint)", "OID out of range"),
        ):
            messages = cycle(peer, [parse(f"SELECT {expression}"), bind(), execute], with_message=True)
            assert messages == [(b"E", "22003", message)], messages
        messages = cycle(peer, [parse("SELECT oid($1)"), frame(b"D", b"S\0")], parameter_description=True)
        assert (b"t", struct.pack("!HI", 1, 20)) in messages, messages
        messages = cycle(peer, [bind([struct.pack("!q", 0xffffffff)], [1], [1]), execute])
        assert messages == [(b"D", struct.pack("!HiI", 1, 4, 0xffffffff))], messages
        assert cycle(peer, [parse("SELECT int8($1)")]) == [(b"E", "42725")]
        peer.query("CREATE FUNCTION public.oid(integer) RETURNS integer LANGUAGE sql AS 'SELECT 17'")
        try:
            assert peer.query("SELECT oid(-1), pg_catalog.oid(-1)") == [["17", "4294967295"]]
        finally:
            peer.query("DROP FUNCTION public.oid(integer)")


def verify_registered_oid_function_casts(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            """SELECT regclass('pg_class'), regnamespace('public'::text),
                      regtype('int4'), regproc('int4eq'::text),
                      regprocedure('int4eq(integer,integer)'),
                      regoperator('=(integer,integer)'),
                      regcollation('"C"'), pg_catalog.regcollation(950),
                      regcollation(950::oid)"""
        ) == [["pg_class", "public", "integer", "int4eq", "int4eq(integer,integer)",
               "=(integer,integer)", '"C"', '"C"', '"C"']]
        for expression in ("regcollation($1)", "regcollation(950::bigint)", "p13_missing_routine($1)"):
            assert cycle(peer, [parse(f"SELECT {expression}")]) == [(b"E", "42883")], expression
        messages = cycle(peer, [
            parse("SELECT pg_catalog.regcollation($1)", (25,)),
            bind([b'pg_catalog."C"'], [1], [1]), execute,
        ])
        assert messages == [(b"D", struct.pack("!HiI", 1, 4, 950))], messages


def verify_binary_functional_casts(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            """SELECT pg_catalog.varchar('xy'::text), "varchar"('xy'::text),
                      pg_catalog.bit(B'101'::varbit), varbit(B'101'::bit),
                      varchar(2) 'xyz', bit(2) '101', bytea('abc'),
                      oid8((-1)::integer), oid8((-1)::bigint), oid8('18446744073709551615')"""
        ) == [["xy", "xy", "101", "1", "xy", "10", r"\x616263",
               "4294967295", "18446744073709551615", "18446744073709551615"]]
        for expression in ("bit('101')", "varchar('xy')"):
            assert cycle(peer, [parse(f"SELECT {expression}")]) == [(b"E", "42601")], expression
        messages = cycle(peer, [
            parse("SELECT pg_catalog.varchar($1)"), frame(b"D", b"S\0"),
            bind([b"abc"], [1], [1]), execute,
        ], parameter_description=True)
        assert (b"t", struct.pack("!HI", 1, 1043)) in messages, messages
        assert (b"D", struct.pack("!Hi", 1, 3) + b"abc") in messages, messages
        messages = cycle(peer, [
            parse("SELECT pg_catalog.oid8($1)"), frame(b"D", b"S\0"),
            bind([struct.pack("!I", 0xffffffff)], [1], [1]), execute,
        ], parameter_description=True)
        assert (b"t", struct.pack("!HI", 1, 26)) in messages, messages
        assert (b"D", struct.pack("!HiQ", 1, 8, 0xffffffff)) in messages, messages
        assert peer.query(
            "SELECT oid, castfunc, castcontext, castmethod FROM pg_cast "
            "WHERE oid BETWEEN 10132 AND 10136 ORDER BY oid"
        ) == [["10132", "0", "i", "b"], ["10133", "754", "i", "f"], ["10134", "481", "i", "f"],
              ["10135", "0", "a", "b"], ["10136", "6436", "a", "f"]]


def verify_bytea_cast_functions(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for type_name, oid, width in (("int2", 21, 2), ("int4", 23, 4), ("int8", 20, 8)):
            payload = (-2).to_bytes(width, "big", signed=True)
            for name, argument_type, value in (("bytea", oid, payload), (type_name, 17, payload)):
                messages = cycle(peer, [
                    parse(f"SELECT pg_catalog.{name}($1)", (argument_type,)),
                    bind([value], [1], [1]), execute,
                ])
                assert messages == [(b"D", struct.pack("!Hi", 1, width) + payload)], messages
        uuid = bytes.fromhex("00112233445566778899aabbccddeeff")
        for name, argument_type in (("uuid", 17), ("bytea", 2950)):
            messages = cycle(peer, [
                parse(f"SELECT pg_catalog.{name}($1)", (argument_type,)),
                bind([uuid], [1], [1]), execute,
            ])
            assert messages == [(b"D", struct.pack("!Hi", 1, 16) + uuid)], messages
        assert peer.query(r"SELECT int4(bytea '\xff'), int8(bytea '\x')") == [["255", "0"]]
        for expression, state, message in (
            (r"int2(bytea '\x001234')", "22003", "smallint out of range"),
            (r"uuid(bytea '\x1234')", "22P03", "invalid input length for type uuid"),
        ):
            messages = cycle(peer, [parse(f"SELECT {expression}"), bind(), execute], with_message=True)
            assert messages == [(b"E", state, message)], messages
        assert cycle(peer, [parse("SELECT bytea($1)")]) == [(b"E", "42725")]


def verify_name_cast_functions(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            """SELECT pg_catalog.name(42), pg_catalog.varchar(42), name(bytea 'x'),
                      pg_catalog.text('x'::name), pg_catalog.varchar('x'::name)"""
        ) == [["42", "42", r"\x78", "x", "x"]]
        for type_oid in (25, 1043):
            messages = cycle(peer, [
                parse("SELECT pg_catalog.name($1)", (type_oid,)),
                bind([("é" * 40).encode()], [1], [1]), execute,
            ])
            clipped = ("é" * 31).encode()
            assert messages == [(b"D", struct.pack("!Hi", 1, len(clipped)) + clipped)], messages
        messages = cycle(peer, [
            parse("SELECT pg_catalog.name($1)"), frame(b"D", b"S\0"),
            bind([b"abc"], [1], [1]), execute,
        ], parameter_description=True)
        assert (b"t", struct.pack("!HI", 1, 19)) in messages, messages
        assert (b"D", struct.pack("!Hi", 1, 3) + b"abc") in messages, messages


def verify_stored_name_values(peers):
    execute = frame(b"E", bytes(5))
    long_name = ("é" * 31 + "ab").encode()
    clipped = ("é" * 31 + "a").encode()
    for peer in peers:
        peer.query(
            "CREATE TABLE wire_stored_name (id int PRIMARY KEY, label name DEFAULT 'saved', n bigint)"
        )
        try:
            peer.query("CREATE UNIQUE INDEX wire_stored_name_idx ON wire_stored_name(label)")
            peer.query("INSERT INTO wire_stored_name(id,n) VALUES (1,9000000000)")
            peer.query("INSERT INTO wire_stored_name VALUES (2,'',-9000000000),(3,NULL,71)")
            insert = parse("INSERT INTO wire_stored_name VALUES (4,$1,72) RETURNING label", (19,))
            assert cycle(peer, [insert, bind([long_name], [1], [1]), execute]) == [(b"E", "42622")]
            messages = cycle(peer, [insert, bind([long_name], [0], [1]), execute])
            assert messages == [(b"D", struct.pack("!Hi", 1, len(clipped)) + clipped)], messages
            binary_name = ("é" * 31 + "b").encode()
            messages = cycle(peer, [
                parse("INSERT INTO wire_stored_name VALUES (6,$1,74) RETURNING label", (19,)),
                bind([binary_name], [1], [1]), execute,
            ])
            assert messages == [(b"D", struct.pack("!Hi", 1, len(binary_name)) + binary_name)], messages
            assert peer.query("SELECT label,n FROM wire_stored_name ORDER BY id") == [
                ["saved", "9000000000"], ["", "-9000000000"], [None, "71"],
                [clipped.decode(), "72"], [binary_name.decode(), "74"],
            ]
            assert peer.query("SELECT id FROM wire_stored_name WHERE label='saved'::name") == [["1"]]
            assert peer.query(
                "SELECT atttypid,attlen,attstorage,attcollation FROM pg_attribute "
                "WHERE attrelid='wire_stored_name'::regclass AND attname='label'"
            ) == [["19", "64", "p", "950"]]
            assert peer.query("SELECT typalign FROM pg_type WHERE oid=19") == [["c"]]
            peer.query('ALTER TABLE wire_stored_name ADD COLUMN quoted "name" DEFAULT \'quoted\'')
            peer.query("ALTER TABLE wire_stored_name ADD COLUMN qualified pg_catalog.name DEFAULT 'qualified'")
            assert peer.query("SELECT quoted,qualified FROM wire_stored_name WHERE id=1") == [["quoted", "qualified"]]
            assert cycle(peer, [
                parse("INSERT INTO wire_stored_name(id,label,n) VALUES (5,'saved',73)"), bind(), execute,
            ]) == [(b"E", "23505")]
        finally:
            peer.query("DROP TABLE wire_stored_name")


def verify_stored_name_arrays(peers):
    execute = frame(b"E", bytes(5))
    label = ("é" * 31 + "a").encode()
    payload = struct.pack("!iiiiii", 1, 1, 19, 3, -2, len(label)) + label + struct.pack("!ii", -1, 0)
    for peer in peers:
        peer.query(
            """CREATE TABLE wire_stored_name_array
               (id int PRIMARY KEY, labels name[] DEFAULT '{saved,NULL,""}', tail bigint)"""
        )
        try:
            peer.query("INSERT INTO wire_stored_name_array(id,tail) VALUES (1,9000000000)")
            peer.query("INSERT INTO wire_stored_name_array VALUES (2,'{}',-9000000000),(3,NULL,71)")
            messages = cycle(peer, [
                parse("INSERT INTO wire_stored_name_array VALUES (4,$1,72) RETURNING labels", (1003,)),
                bind([payload], [1], [1]), execute,
            ])
            expected = [(b"D", struct.pack("!Hi", 1, len(payload)) + payload)]
            assert messages == expected, messages
            messages = cycle(peer, [
                parse("SELECT labels FROM wire_stored_name_array WHERE id=4"),
                bind(results=[1]), execute,
            ])
            assert messages == expected, messages
            assert peer.query("SELECT labels::text,tail FROM wire_stored_name_array WHERE id<4 ORDER BY id") == [
                ['{saved,NULL,""}', "9000000000"], ["{}", "-9000000000"], [None, "71"],
            ]
            assert peer.query(
                "SELECT array_lower(labels,1), labels[-2], labels[-1], labels[0], tail "
                "FROM wire_stored_name_array WHERE id=4"
            ) == [["-2", label.decode(), None, "", "72"]]
        finally:
            peer.query("DROP TABLE wire_stored_name_array")


def verify_registered_collation(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        assert peer.query(
            """SELECT 'pg_catalog."C"'::regcollation, '"default"'::regcollation,
                      'ucs_basic'::regcollation::text, '-'::regcollation, '4294967295'::regcollation,
                      to_regcollation('public.missing'), to_regcollation(''), to_regcollation(NULL),
                      'postgres.pg_catalog."C"'::regcollation"""
        ) == [['"C"', '"default"', 'ucs_basic', '-', '4294967295', None, None, None, '"C"']]
        assert peer.query(
            "SELECT oid, typarray FROM pg_type WHERE typname = 'regcollation'"
        ) == [["4191", "4192"]]
        assert peer.query(
            "SELECT oid, castsource, casttarget, castfunc, castcontext, castmethod FROM pg_cast "
            "WHERE oid BETWEEN 10081 AND 10087 ORDER BY oid"
        ) == [["10081", "26", "4191", "0", "i", "b"], ["10082", "4191", "26", "0", "i", "b"],
              ["10083", "20", "4191", "1287", "i", "f"], ["10084", "21", "4191", "313", "i", "f"],
              ["10085", "23", "4191", "0", "i", "b"], ["10086", "4191", "20", "1288", "a", "f"],
              ["10087", "4191", "23", "0", "a", "b"]]
        assert peer.query(
            "SELECT (-1::smallint)::regcollation::bigint, (950::smallint)::regcollation, "
            "(4294967295::bigint)::regcollation::integer, pg_catalog.oid(4294967295::bigint), "
            "pg_catalog.int8('4294967295'::oid)"
        ) == [["4294967295", '"C"', "-1", "4294967295", "4294967295"]]
        messages = cycle(peer, [
            parse("SELECT pg_catalog.to_regcollation($1)"), frame(b'D', b'S\0'),
            bind([b'pg_catalog."C"'], [1], [1]), execute,
        ], parameter_description=True)
        assert (b't', struct.pack("!HI", 1, 25)) in messages, messages
        [description] = [body for kind, body in messages if kind == b'T']
        type_offset = description.index(b'\0', 2) + 1 + 6
        assert struct.unpack_from("!I", description, type_offset)[0] == 4191, messages
        assert (b'D', struct.pack("!HiI", 1, 4, 950)) in messages, messages
        messages = cycle(peer, [parse("SELECT $1::regcollation", (4191,)),
                                bind([struct.pack("!I", 950)], [1], [0]), execute])
        assert messages == [(b'D', struct.pack("!Hi", 1, 3) + b'"C"')], messages
        for value, state, message in (
            (b"pg_catalog.missing", "42704",
             'collation "pg_catalog.missing" for encoding "UTF8" does not exist'),
            (b"950 ", "42704", 'collation "950" for encoding "UTF8" does not exist'),
            (b"pg_catalog..C", "42602", "invalid name syntax"),
            (("é" * 40).encode(), "42704",
             f'collation "{"é" * 31}" for encoding "UTF8" does not exist'),
            (b'other.pg_catalog."C"', "0A000",
             "cross-database references are not implemented: other.pg_catalog.C"),
            (b"a.b.c.d", "42601", "improper qualified name (too many dotted names): a.b.c.d"),
        ):
            messages = cycle(peer, [parse("SELECT $1::regcollation"),
                                    bind([value]), execute], with_message=True)
            assert messages == [(b'E', state, message)], messages
        for value in (b"-1", b"4294967296"):
            messages = cycle(peer, [parse("SELECT $1::bigint::regcollation"),
                                    bind([value]), execute], with_message=True)
            assert messages == [(b'E', "22003", "OID out of range")], messages


def verify_registered_collation_storage(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for column_type, state in (
            ("nonexistent.regcollation", "3F000"),
            ("public.regcollation", "42704"),
            ("other.pg_catalog.regcollation", "0A000"),
        ):
            messages = cycle(peer, [
                parse(f"CREATE TABLE wire_regcollation_storage (col {column_type})"),
                bind(), execute,
            ])
            assert messages == [(b"E", state)], (column_type, messages)
        peer.query(
            """CREATE TABLE wire_regcollation_storage (
                 col pg_catalog.regcollation PRIMARY KEY,
                 items postgres."pg_catalog"."regcollation"[] DEFAULT '{}')"""
        )
        try:
            peer.query("""INSERT INTO wire_regcollation_storage VALUES ('"C"', '{"-",NULL,4294967295}')""")
            peer.query("INSERT INTO wire_regcollation_storage (col) VALUES ('4294967295')")
            assert peer.query("SELECT col, items FROM wire_regcollation_storage ORDER BY col") == [
                ['"C"', '{-,NULL,4294967295}'], ['4294967295', '{}'],
            ]
            query = "SELECT col, items FROM wire_regcollation_storage WHERE col = $1"
            messages = cycle(peer, [parse(query), frame(b"D", b"S\0")], parameter_description=True)
            assert (b"t", struct.pack("!HI", 1, 26)) in messages, messages
            data = struct.pack("!iiIiiiIiiI", 1, 1, 4191, 3, 1, 4, 0, -1, 4, 0xffffffff)
            expected = struct.pack("!HiIi", 2, 4, 950, len(data)) + data
            assert cycle(peer, [bind([struct.pack("!I", 950)], [1], [1]), execute]) == [(b"D", expected)]
            messages = cycle(peer, [
                parse("INSERT INTO wire_regcollation_storage VALUES ($1,$2) RETURNING col, items"),
                bind([struct.pack("!I", 0), data], [1, 1], [1]), execute,
            ], with_message=True)
            assert messages == [(b"D", struct.pack("!HiIi", 2, 4, 0, len(data)) + data)], messages
            messages = cycle(peer, [
                parse("INSERT INTO wire_regcollation_storage (col) VALUES ($1)"),
                bind([struct.pack("!I", 950)], [1]), execute,
            ])
            assert messages == [(b"E", "23505")], messages
            peer.query(
                "ALTER TABLE wire_regcollation_storage "
                "ADD COLUMN stored_oid pg_catalog.oid DEFAULT '4294967295'"
            )
            assert peer.query("SELECT DISTINCT stored_oid FROM wire_regcollation_storage") == [["4294967295"]]
            peer.query(
                "ALTER TABLE wire_regcollation_storage "
                "ADD COLUMN stored_oids pg_catalog.oid[] DEFAULT '[-1:1]={0,NULL,4294967295}'"
            )
            oid_array = struct.pack("!iiIiiiIiiI", 1, 1, 26, 3, -1, 4, 0, -1, 4, 0xffffffff)
            array_row = (b"D", struct.pack("!Hi", 1, len(oid_array)) + oid_array)
            messages = cycle(peer, [
                parse("INSERT INTO wire_regcollation_storage (col, stored_oids) VALUES (1,$1) "
                      "RETURNING stored_oids"),
                bind([oid_array], [1], [1]), execute,
            ], with_message=True)
            assert messages == [array_row], messages
            messages = cycle(peer, [
                parse("SELECT stored_oids FROM wire_regcollation_storage WHERE col IN (1,950) ORDER BY col"),
                bind(results=[1]), execute,
            ])
            assert messages == [array_row, array_row], messages
        finally:
            peer.query("DROP TABLE wire_regcollation_storage")


def verify_soft_type_lookup(peers):
    for peer in peers:
        assert peer.query(
            "SELECT oid, proname, proargtypes, prorettype, provolatile, proisstrict, "
            "obj_description(oid, 'pg_proc') FROM pg_proc WHERE oid=3493"
        ) == [["3493", "to_regtype", "25", "2206", "s", "t", "convert type name to regtype"]]
        assert peer.query(
            "SELECT to_regtype('integer[]')::oid, to_regtype('integer[4][]')::oid, "
            "to_regtype('bigint ARRAY[4]')::oid, to_regtype('pg_catalog.int4')::oid, "
            "to_regtype('character varying(12)')::oid, to_regtype('missing_type(1,2)[]'), "
            "to_regtype('missing_schema.missing_type[3]'), to_regtype(''), to_regtype(NULL), "
            "to_regtype('-')::oid, to_regtype('4294967296')"
        ) == [["1007", "1007", "1016", "23", "1043", None, None, None, None, "0", None]]
        assert peer.query(
            "SELECT to_regtype('char varying(8)')::oid, to_regtype('nchar varying(8)')::oid, "
            "to_regtype('national character varying(8)')::oid"
        ) == [["1043", "1043", "1043"]]
        peer.query("CREATE FUNCTION p13_varchar_alias(varchar) RETURNS boolean LANGUAGE SQL AS 'SELECT true'")
        assert peer.query(
            "SELECT to_regprocedure('p13_varchar_alias(national char varying(8))')::oid"
        ) == peer.query("SELECT 'p13_varchar_alias(varchar)'::regprocedure::oid")
        peer.query("DROP FUNCTION p13_varchar_alias(varchar)")
        for spelling, state in (
            ("missing_type extra", "42601"), ("missing_type(1 +)", "42601"),
            ("varchar(0)", "22023"),
        ):
            messages = cycle(peer, [
                parse("SELECT pg_catalog.to_regtype($1)"), bind([spelling.encode()]),
                frame(b'E', b'\0' + struct.pack("!I", 0)),
            ])
            assert messages == [(b'E', state)], messages
        messages = cycle(peer, [
            parse("SELECT pg_catalog.to_regtype($1)"), frame(b'D', b'S\0'),
            bind([b"pg_catalog.int4"], [1], [1]), frame(b'E', b'\0' + struct.pack("!I", 0)),
        ], parameter_description=True)
        assert (b't', struct.pack("!HI", 1, 25)) in messages, messages
        assert (b'D', struct.pack("!HiI", 1, 4, 23)) in messages, messages


def verify_soft_operator_lookup(peers):
    for peer in peers:
        assert peer.query(
            "SELECT oid, proname, proargtypes, prorettype, provolatile, proisstrict "
            "FROM pg_proc WHERE oid=3476"
        ) == [["3476", "to_regoperator", "25", "2204", "s", "t"]]
        assert peer.query(
            "SELECT to_regoperator('pg_catalog.<(inet,inet)')::oid, to_regoperator('1203'), "
            "to_regoperator('4294967296'), to_regoperator('-'), to_regoperator(''), "
            "to_regoperator('<(inet)'), to_regoperator('<(inet,inet,inet)'), "
            "to_regoperator('<(inet,)'), to_regoperator('~(NONE,text)'), to_regoperator(NULL)"
        ) == [["1203", "<(inet,inet)", None, None, None, None, None, None, None, None]]
        assert peer.query(
            """SELECT to_regoperator('"<"(inet,inet)')::oid,
                      to_regoperator('pg_catalog."<"(inet,inet)')::oid,
                      to_regoperator('<(anyelement[],inet)')"""
        ) == [["1203", "1203", None]]
        messages = cycle(peer, [
            parse("SELECT pg_catalog.to_regoperator($1)"), frame(b'D', b'S\0'),
            bind([b"<(inet,inet)"], [1], [1]), frame(b'E', b'\0' + struct.pack("!I", 0)),
        ], parameter_description=True)
        assert (b't', struct.pack("!HI", 1, 25)) in messages, messages
        assert (b'D', struct.pack("!HiI", 1, 4, 1203)) in messages, messages
        messages = cycle(peer, [
            parse("SELECT to_regoperator('<(inet extra,inet)')"), bind(),
            frame(b'E', b'\0' + struct.pack("!I", 0)),
        ])
        assert messages == [(b'E', "42601")], messages
        for spelling, sqlstate in (("NONE[]", "42601"), ('"none"[]', "42704")):
            messages = cycle(peer, [
                parse(f"SELECT '<({spelling},inet)'::regoperator"), bind(),
                frame(b'E', b'\0' + struct.pack("!I", 0)),
            ])
            assert messages == [(b'E', sqlstate)], messages


def verify_stored_regclass_drops(peers):
    def reject_drop(peer, kind, name):
        try:
            peer.query(f"DROP {kind} {name}")
        except WireError as error:
            assert error.sqlstate == "2BP01", error
        else:
            raise AssertionError(f"DROP {kind} {name} unexpectedly succeeded")

    for peer in peers:
        peer.query("CREATE TABLE p12_regclass_target (id integer)")
        peer.query("CREATE INDEX p12_regclass_index ON p12_regclass_target (id)")
        peer.query("CREATE VIEW p12_regclass_view AS SELECT id FROM p12_regclass_target")
        for kind, name in (
            ("INDEX", "p12_regclass_index"), ("VIEW", "p12_regclass_view"),
            ("TABLE", "p12_regclass_target"),
        ):
            peer.query(
                f"CREATE FUNCTION p12_regclass_default(oid DEFAULT '{name}'::regclass) "
                "RETURNS oid LANGUAGE SQL AS 'SELECT $1'"
            )
            for explicit in (False, True):
                if explicit:
                    peer.query("BEGIN")
                reject_drop(peer, kind, name)
                if explicit:
                    peer.query("ROLLBACK")
            if kind == "INDEX":
                reject_drop(peer, "INDEX CONCURRENTLY", name)
                assert peer.query(
                    f"SELECT indisvalid, indisready, indislive FROM pg_index "
                    f"WHERE indexrelid='{name}'::regclass"
                ) == [["t", "t", "t"]]
            peer.query(
                f"CREATE TABLE p12_regclass_owner (id bigint DEFAULT ('{name}'::regclass::oid::bigint))"
            )
            if kind == "TABLE":
                peer.query(f"CREATE VIEW p12_cascade_view AS SELECT id FROM {name}")
                peer.query(
                    "CREATE FUNCTION p12_cascade_routine(oid DEFAULT 'p12_cascade_view'::regclass) "
                    "RETURNS oid LANGUAGE SQL AS 'SELECT $1'"
                )
                peer.query("CREATE VIEW p12_cascade_leaf AS SELECT p12_cascade_routine() AS id")
            target_oid = peer.query(f"SELECT '{name}'::regclass::oid")[0][0]
            assert peer.query("SELECT p12_regclass_default()") == [[target_oid]]
            peer.query("BEGIN")
            peer.query(f"DROP {kind} {name} CASCADE")
            assert peer.query("SELECT to_regprocedure('p12_regclass_default(oid)')") == [[None]]
            assert peer.query("INSERT INTO p12_regclass_owner DEFAULT VALUES RETURNING id") == [[None]]
            peer.query("ROLLBACK")
            assert peer.query("SELECT p12_regclass_default()") == [[target_oid]]
            assert peer.query("INSERT INTO p12_regclass_owner DEFAULT VALUES RETURNING id") == [[target_oid]]
            peer.query(f"DROP {kind} {name} CASCADE")
            assert peer.query("SELECT to_regprocedure('p12_regclass_default(oid)')") == [[None]]
            assert peer.query("INSERT INTO p12_regclass_owner DEFAULT VALUES RETURNING id") == [[None]]
            peer.query("DROP TABLE p12_regclass_owner")
            if kind == "TABLE":
                assert peer.query(
                    "SELECT to_regclass('p12_cascade_view'), "
                    "to_regprocedure('p12_cascade_routine(oid)'), to_regclass('p12_cascade_leaf')"
                ) == [[None, None, None]]


def verify_prefix_view_metadata(peers):
    for peer in peers:
        peer.query("CREATE TABLE p13_prefix_source (n numeric(8,2))")
        peer.query("INSERT INTO p13_prefix_source VALUES (1.25)")
        peer.query("CREATE VIEW p13_prefix_view AS SELECT +n AS pos, -n AS neg, @n AS mag "
                   "FROM p13_prefix_source")
        assert peer.query(
            "SELECT attname, atttypid::oid, atttypmod FROM pg_attribute "
            "WHERE attrelid='p13_prefix_view'::regclass AND attnum>0 ORDER BY attnum"
        ) == [["pos", "1700", "-1"], ["neg", "1700", "-1"], ["mag", "1700", "-1"]]
        assert peer.query("SELECT * FROM p13_prefix_view") == [["1.25", "-1.25", "1.25"]]
        peer.query("DROP VIEW p13_prefix_view")
        peer.query("DROP TABLE p13_prefix_source")


def verify_prefix_index_display(peers):
    for peer in peers:
        peer.query("CREATE TABLE p13_prefix_display (a integer, b double precision, bits bit(4))")
        peer.query(
            "CREATE INDEX p13_prefix_display_idx ON p13_prefix_display "
            "((+a),(-a),(@a),(~a),(|/b),(||/b),(~bits))"
        )
        index = "'p13_prefix_display_idx'::regclass"
        assert peer.query(f"SELECT pg_get_indexdef({index}), pg_get_indexdef({index},1,true)") == [[
            "CREATE INDEX p13_prefix_display_idx ON public.p13_prefix_display USING btree "
            "(((+ a)), ((- a)), ((@ a)), ((~ a)), ((|/ b)), ((||/ b)), ((~ bits)))",
            "(+ a)",
        ]]
        peer.query("INSERT INTO p13_prefix_display VALUES (2, 4, B'1010')")
        assert peer.query("SELECT +a FROM p13_prefix_display WHERE +a = 2") == [["2"]]
        peer.query("DROP TABLE p13_prefix_display")


def verify_prefix_operator_catalog(peers):
    signatures = (
        (484, "bigint", 20, 462, "int8um"),
        (558, "integer", 23, 212, "int4um"),
        (559, "smallint", 21, 213, "int2um"),
        (584, "real", 700, 206, "float4um"),
        (585, "double precision", 701, 220, "float8um"),
        (1336, "interval", 1186, 1168, "interval_um"),
        (1751, "numeric", 1700, 1771, "numeric_uminus"),
    )
    other_signatures = (
        ("@", 473, "bigint", 20, 1230, "int8abs", "absolute value"),
        ("@", 590, "real", 700, 207, "float4abs", "absolute value"),
        ("@", 595, "double precision", 701, 221, "float8abs", "absolute value"),
        ("|/", 596, "double precision", 701, 230, "dsqrt", "square root"),
        ("||/", 597, "double precision", 701, 231, "dcbrt", "cube root"),
        ("@", 682, "smallint", 21, 1253, "int2abs", "absolute value"),
        ("@", 773, "integer", 23, 1251, "int4abs", "absolute value"),
        ("@", 1763, "numeric", 1700, 1704, "numeric_abs", "absolute value"),
        ("~", 1794, "bit", 1560, 1676, "bitnot", "bitwise not"),
        ("~", 1877, "smallint", 21, 1895, "int2not", "bitwise not"),
        ("~", 1883, "integer", 23, 1901, "int4not", "bitwise not"),
        ("~", 1889, "bigint", 20, 1907, "int8not", "bitwise not"),
        ("+", 1916, "bigint", 20, 1910, "int8up", "unary plus"),
        ("+", 1917, "smallint", 21, 1911, "int2up", "unary plus"),
        ("+", 1918, "integer", 23, 1912, "int4up", "unary plus"),
        ("+", 1919, "real", 700, 1913, "float4up", "unary plus"),
        ("+", 1920, "double precision", 701, 1914, "float8up", "unary plus"),
        ("+", 1921, "numeric", 1700, 1915, "numeric_uplus", "unary plus"),
    )
    signatures = tuple(("-", *signature, "negate") for signature in signatures) + other_signatures
    for peer in peers:
        for operator, oid, spelling, type_oid, proc_oid, name, description in signatures:
            rows = peer.query(
                "SELECT o.oid, o.oprkind, o.oprleft::oid, o.oprright::oid, o.oprresult::oid, "
                "p.oid, p.proname, p.proisstrict, p.provolatile, obj_description(o.oid, 'pg_operator') "
                "FROM pg_operator o JOIN pg_proc p ON o.oprcode::oid=p.oid "
                f"WHERE o.oid = to_regoperator('pg_catalog.{operator}(NONE,{spelling})')::oid"
            )
            assert rows == [[str(oid), "l", "0", str(type_oid), str(type_oid),
                             str(proc_oid), name, "t", "i", description]], rows
            assert peer.query(f"SELECT {oid}::regoperator") == [[f"{operator}(NONE,{spelling})"]]
        assert peer.query(
            "SELECT int8up(2::bigint), int2up((-3)::smallint), int4up(4), "
            "float4up(1.5::real), float8up((-0.0)::double precision), "
            "numeric_uplus(1.50::numeric), bitnot(B'101001011'), bitnot(NULL)"
        ) == [["2", "-3", "4", "1.5", "0", "1.50", "010110100", None]]
        assert peer.query(
            "SELECT int2um(2::smallint), int4um(3), int8um(4::bigint), "
            "float4um(1.5::real), float8um(2.5::double precision), "
            "interval_um('1 day'::interval), numeric_uminus('1.50'::numeric), int4um(NULL)"
        ) == [["-2", "-3", "-4", "-1.5", "-2.5", "-1 days", "-1.50", None]]
        messages = cycle(peer, [
            parse("SELECT pg_catalog.int8um($1)"), frame(b'D', b'S\0'),
            bind([struct.pack("!q", 7)], [1], [1]), frame(b'E', b'\0' + struct.pack("!I", 0)),
        ], parameter_description=True)
        assert (b't', struct.pack("!HI", 1, 20)) in messages, messages
        assert (b'D', struct.pack("!Hiq", 1, 8, -7)) in messages, messages


def verify_inet_comparison_catalog(peers):
    for peer in peers:
        rows = peer.query(
            "SELECT oid, oprname, oprcom::oid, oprnegate::oid, oprcode::oid, "
            "oprrest::oid, oprjoin::oid, oprcanmerge, oprcanhash "
            "FROM pg_catalog.pg_operator WHERE oprleft = 869 AND oprright = 869 "
            "AND oid BETWEEN 1201 AND 1206 ORDER BY oid"
        )
        assert rows == [
            ["1201", "=", "1201", "1202", "920", "101", "105", "t", "t"],
            ["1202", "<>", "1202", "1201", "925", "102", "106", "f", "f"],
            ["1203", "<", "1205", "1206", "921", "103", "107", "f", "f"],
            ["1204", "<=", "1206", "1205", "922", "336", "386", "f", "f"],
            ["1205", ">", "1203", "1204", "923", "104", "108", "f", "f"],
            ["1206", ">=", "1204", "1203", "924", "337", "398", "f", "f"],
        ], rows
        rows = peer.query(
            "SELECT oid, proname, prosrc, proisstrict, proleakproof, provolatile "
            "FROM pg_catalog.pg_proc WHERE oid BETWEEN 920 AND 925 ORDER BY oid"
        )
        assert rows == [
            [str(oid), name, name, "t", "t", "i"]
            for oid, name in enumerate(
                ("network_eq", "network_lt", "network_le", "network_gt", "network_ge", "network_ne"), 920
            )
        ], rows
        assert peer.query(
            "SELECT '<(inet,inet)'::regoperator::oid, 1203::oid::regoperator, "
            "'network_lt(inet,inet)'::regprocedure::oid, "
            "pg_catalog.network_lt(inet '192.0.2.250/25', inet '192.0.2.128/26')"
        ) == [["1203", "<(inet,inet)", "921", "t"]]
        assert peer.query(
            "SELECT pg_catalog.pg_operator_is_visible(1201), "
            "pg_catalog.pg_operator_is_visible(0) IS NULL, "
            "pg_catalog.obj_description(1201, 'pg_operator')"
        ) == [["t", "t", "equal"]]


def verify_inet_text_input(peers):
    execute = frame(b"E", bytes(5))
    for peer in peers:
        for value, binary, text in (
            ("192.0.2/24", "02180004c0000200", b"192.0.2.0/24"),
            ("192.0.2./24", "02180004c0000200", b"192.0.2.0/24"),
            ("192.000.2.129", "02200004c0000281", b"192.0.2.129/32"),
            ("2001:0DB8::7/64", "0340001020010db8000000000000000000000007", b"2001:db8::7/64"),
            ("2001:db8::7:/64", "0340001020010db8000000000000000000000007", b"2001:db8::7/64"),
            ("::ffff:192.0.2.1", "0380001000000000000000000000ffffc0000201", b"::ffff:192.0.2.1/128"),
            ("::ffff:192.2", "0380001000000000000000000000ffffc0020000", b"::ffff:192.2.0.0/128"),
            ("::.192.2.1", "0380001000000000000000000000000000c00201", b"::0.192.2.1/128"),
            ("::ffff:192.0.2./128", "0380001000000000000000000000ffffc0000200", b"::ffff:192.0.2.0/128"),
        ):
            payload = bytes.fromhex(binary)
            expected = struct.pack("!Hi", 2, len(payload)) + payload + struct.pack("!i", len(text)) + text
            frames = [parse("SELECT $1::inet, $1::inet::text"),
                      bind((value.encode(),), results=(1, 0)), execute]
            assert cycle(peer, frames) == [(b"D", expected)], value
            frames = [parse(f"SELECT inet '{value}', '{value}'::inet::text"),
                      bind(results=(1, 0)), execute]
            assert cycle(peer, frames) == [(b"D", expected)], value
        for value in (b"192.0.2", b"192.0.2.256", b"::1/0128", b"2001::db8::7", b"::1/129",
                      b"::ffff:192.00.2.1", b"::ffff:192.0.2."):
            frames = [parse("SELECT $1::inet"), bind((value,)), execute]
            assert cycle(peer, frames) == [(b"E", "22P02")], value


def main(ports):
    peers = [RawConnection(port, 'binary-values') for port in ports]
    try:
        for port in ports:
            verify_alter_routine_cross_session(port)
            verify_scalar_routine_catalog_boundary(port)
            verify_inlined_from_routine_portal(port)
            verify_portal_cancel(port)
            verify_suspended_portal_disconnect(port)
            verify_suspended_routine_catalog(port)
            verify_suspended_routine_catalog(port, private_replacement=True)
            verify_suspended_routine_catalog(port, warm=False)
            verify_suspended_routine_catalog(port, warm=False, fetch_size=2)
            verify_suspended_routine_catalog(port, warm=False, nested=True)
        verify_inet_binary_input(peers)
        verify_inet_array_binary_input(peers)
        verify_xid_array_binary_input(peers)
        verify_oid_alias_array_binary_input(peers)
        verify_record_array_formats(peers)
        verify_cstring_array_formats(peers)
        verify_bind_utf8_diagnostics(peers)
        verify_pseudotype_descriptions(peers)
        verify_inet_text_input(peers)
        verify_inet_comparison_catalog(peers)
        verify_server_status_routine_catalog(peers)
        verify_partition_and_publication_out_catalog(peers)
        verify_activity_routine_catalog(peers)
        verify_scalar_acl_text_input(peers)
        verify_acl_array_input(peers)
        verify_acl_explode(peers)
        verify_acl_defaults(peers)
        verify_makeaclitem(peers)
        verify_aclitem_equality(peers)
        verify_aclitem_hashes(peers)
        verify_acl_containment(peers)
        verify_legacy_acl_operators(peers)
        verify_array_predicate_functions(peers)
        verify_explicit_database_privileges(peers)
        verify_explicit_role_privileges(peers)
        verify_bootstrap_role_memberships(peers)
        verify_transactional_role_memberships(peers)
        verify_role_inheritance_default(peers)
        verify_extended_role_memberships(peers)
        verify_rewind_routine_catalog(peers)
        verify_scalar_acl_binary_results(peers)
        verify_additional_native_catalog_signatures(peers)
        verify_replica_identity_index(peers)
        verify_regclass_view_dependencies(peers)
        verify_regclass_sequence_defaults(peers)
        verify_missing_sequence_oid_defaults(peers)
        verify_unary_minus_resolution(peers)
        verify_bigint_arithmetic_overflow(peers)
        verify_oidvector_comparisons(peers)
        verify_binary_array_header_diagnostics(peers)
        verify_binary_array_element_diagnostics(peers)
        verify_soft_routine_lookup(peers)
        verify_integer_sum_transitions(peers)
        verify_temporal_cast_indexes(peers)
        verify_scalar_array_aggregate_types(peers)
        verify_array_input_aggregate(peers)
        verify_soft_namespace_lookup(peers)
        verify_oid_function_syntax(peers)
        verify_registered_oid_function_casts(peers)
        verify_binary_functional_casts(peers)
        verify_bytea_cast_functions(peers)
        verify_name_cast_functions(peers)
        verify_stored_name_values(peers)
        verify_stored_name_arrays(peers)
        verify_registered_collation(peers)
        verify_registered_collation_storage(peers)
        verify_soft_type_lookup(peers)
        verify_soft_operator_lookup(peers)
        verify_prefix_operator_catalog(peers)
        verify_prefix_index_display(peers)
        verify_prefix_view_metadata(peers)
        verify_stored_regclass_drops(peers)
        execute = frame(b'E', bytes(5))
        for oids in ((), (23,), (0, 0)):
            frames = [parse('SELECT $1::integer, $2::bigint', oids),
                      bind((b'7', b'42')), execute]
            expected = [(b'D', struct.pack('!Hi1si2s', 2, 1, b'7', 2, b'42'))]
            for peer in peers:
                assert cycle(peer, frames) == expected, oids
        for peer in peers:
            assert cycle(peer, [parse('SELECT $1 IS NULL')]) == [(b'E', '42P18')]
        for p in peers:
            p.query('CREATE TABLE binary_values (t text, v varchar, b bytea, j json, k jsonb, n numeric)')
        oids = (25, 1043, 17, 114, 3802, 1700)
        numbers = [bytes.fromhex(x) for x in (
            '00030001400000040001092902a6', '0000000000000002',
            '00000000c0000000', '00000000d0000020', '00000000f0000020',
            '000200000000000100010929', '0001ffff0000000204d2',
            '00010003c00000070001')]
        for i, number in enumerate(numbers):
            values = ('żółć'.encode(), b'', b'\x00\xff', b' {"x":1,"x":2} ',
                      b'\x01{"x":1,"x":2}', number)
            if i == 1:
                values = (None,) * 5 + (number,)
            sql = 'INSERT INTO binary_values VALUES ($1,$2,$3,$4,$5,$6)'
            outputs = [cycle(p, [parse(sql, oids), bind(values, (1,)), frame(b'E', b'\0' + struct.pack('!I', 0))]) for p in peers]
            assert outputs == [[], []], outputs
        # Cross the 1 MiB Bind spool threshold and externalize large values.
        large = b'x' * 1100000
        values = (large, large, large, b'"' + large + b'"', b'\x01"' + large + b'"', numbers[0])
        outputs = [cycle(p, [parse(sql, oids), bind(values, (1,)), frame(b'E', b'\0' + struct.pack('!I', 0))]) for p in peers]
        assert outputs == [[], []], outputs
        mixed = (b'mixed', b'varchar', b'\x00\xff', b'{"a":1}', b'\x01{}', numbers[0])
        outputs = [cycle(p, [parse(sql, oids), bind(mixed, (0, 0, 1, 0, 1, 1)),
                             frame(b'E', b'\0' + struct.pack('!I', 0))]) for p in peers]
        assert outputs == [[], []], outputs
        for formats in ((1,), (1, 0, 1, 0, 1, 1)):
            frames = [parse('SELECT * FROM binary_values'), bind(results=formats),
                      frame(b'D', b'P\0'), frame(b'E', b'\0' + struct.pack('!I', 0))]
            outputs = [cycle(p, frames) for p in peers]
            # RowDescription includes relation OIDs, which differ between peers.
            rows = [[body for kind, body in out if kind == b'D'] for out in outputs]
            assert rows[0] == rows[1] and len(rows[0]) == len(numbers) + 2
        for oid, value in ((1700, b''), (1700, bytes.fromhex('0000000011110000')),
                           (1700, bytes.fromhex('0000000000004000')),
                           (1700, bytes.fromhex('00010000000000002710')),
                           (1700, bytes.fromhex('000000000000000000')),
                           (3802, b''), (3802, b'\x02{}'),
                           (25, b'\xff'), (25, b'a\x00b'), (114, b'{')):
            column = {1700: 'n', 3802: 'k', 25: 't', 114: 'j'}[oid]
            frames = [parse(f'INSERT INTO binary_values ({column}) VALUES ($1)', (oid,)),
                      bind((value,), (1,)), frame(b'E', b'\0' + struct.pack('!I', 0))]
            outputs = [cycle(p, frames) for p in peers]
            assert outputs[0] == outputs[1] and outputs[0][0][0] == b'E', (oid, value, outputs)
        for value in (bytes.fromhex('000000001111'), bytes.fromhex('0001000000000000271000')):
            frames = [parse('INSERT INTO binary_values (n) VALUES ($1)', (1700,)),
                      bind((value,), (1,)), frame(b'E', b'\0' + struct.pack('!I', 0))]
            outputs = [cycle(p, frames, with_message=True) for p in peers]
            assert outputs[0] == outputs[1] and outputs[0][0][0] == b'E', (value, outputs)
        for p in peers:
            assert p.query('ANALYZE binary_values') == []
        for query, oids, params, expected_count in (
            ('SELECT $1::text, $2::numeric', (25, 1700), ('żółć'.encode(), numbers[0]), 1),
            ('SELECT t,n FROM binary_values WHERE t=$1', (25,), ('żółć'.encode(),), 7),
            ('SELECT n FROM binary_values WHERE t=$1 ORDER BY n LIMIT 1', (25,), ('żółć'.encode(),), 1),
        ):
            frames = [parse(query, oids), bind(params, (1,), (1,)),
                      frame(b'D', b'P\0'), frame(b'E', b'\0' + struct.pack('!I', 0))]
            outcomes = [cycle(p, frames) for p in peers]
            rows = [[body for kind, body in out if kind == b'D'] for out in outcomes]
            assert rows[0] == rows[1] and len(rows[0]) == expected_count, (query, outcomes)
        frames = [parse('SELECT $1::text, $2::numeric', (25, 1700)),
                  frame(b'D', b'S\0'), bind(('abc'.encode(), numbers[0]), (1,), (1,)),
                  frame(b'D', b'P\0'), frame(b'E', b'\0' + struct.pack('!I', 0))]
        outcomes = [cycle(p, frames) for p in peers]
        assert outcomes[0] == outcomes[1], outcomes
        for p in peers:
            p.query('CREATE TABLE binary_drift (v text)')
            assert cycle(p, [parse('SELECT v FROM binary_drift', name=b'drift')]) == []
            p.query('DROP TABLE binary_drift')
            p.query('CREATE TABLE binary_drift (v text)')
            assert cycle(p, [bind(statement=b'drift'), frame(b'E', b'\0' + struct.pack('!I', 0))]) == []
            p.query('DROP TABLE binary_drift')
            p.query('CREATE TABLE binary_drift (v numeric)')
        for p in peers:
            assert cycle(p, [bind(statement=b'drift')], with_message=True) == [
                (b'E', '0A000', 'cached plan must not change result type')]
            assert cycle(p, [frame(b'D', b'Sdrift\0')], with_message=True) == [
                (b'E', '0A000', 'cached plan must not change result type')]
        verify_integer_binary_formats(peers)
        verify_pseudotype_formats(peers)
        verify_record_binary_output(peers)
        verify_dml_parameter_inference(peers)
        verify_row_assignment_parameter_inference(peers)
        verify_prepared_literal_coercion(peers)
        verify_prepared_literal_reanalysis(peers)
        verify_prepared_regclass_reanalysis(peers)
        verify_simple_case(peers)
        verify_escape_strings(peers)
        verify_database_catalog(peers)
        verify_qualified_operators(peers)
        verify_float_binary_formats(peers)
        verify_temporal_binary_formats(peers)
        verify_bit_and_unsigned_binary_formats(peers)
        verify_collation_for_metadata(peers)
        verify_derived_collations(peers)
        verify_comparison_collations(peers)
        verify_projected_key_collations(peers)
        verify_array_comparison_collations(peers)
        verify_subquery_comparison_collations(peers)
        verify_row_comparison_collations(peers)
        verify_pattern_collations(peers)
        verify_bitwise_parameter_inference(peers)
        verify_bit_logical_catalog_calls(peers)
        verify_bit_shift_catalog_calls(peers)
        verify_varbit_concatenation(peers)
        verify_bit_substring(peers)
        verify_bit_position_and_overlay(peers)
        verify_overlaps_endpoints(peers)
        verify_overlaps_durations(peers)
        verify_ranking_range_offset_parameters(peers)
        verify_range_offset_aggregates(peers)
        verify_catalog_string_binary_formats(peers)
        verify_array_binary_formats(peers)
        verify_configuration_routine_catalog(peers)
        verify_role_catalog_wire_values(peers)
        verify_multiple_ordered_aggregate_spills(peers)
        verify_shared_ordered_string_aggregates(peers)
        verify_index_ordered_aggregate(peers)
        verify_ordered_merge_quota_recovery(peers)
        verify_strict_ordered_aggregate_inputs(peers)
        verify_distinct_aggregate_argument_coercion(peers)
        verify_volatile_ordered_aggregate_inputs(peers)
        verify_repeated_bind_metadata(peers)
        verify_bare_projection_parameters(peers)
        verify_text_side_parameters(peers)
        verify_intersection_and_difference(peers)
        verify_distinct_on(peers)
        verify_grouping_target_references(peers)
        verify_grouping_parameter_clause_order(peers)
        verify_correlated_grouped_expressions(peers)
        verify_window_parameter_clause_order(peers)
        verify_window_key_evaluation_order(peers)
        verify_aggregate_parameter_inference(peers)
        verify_grouped_aggregate_filter(peers)
        verify_window_aggregate_filter(peers)
        verify_type_neutral_parameter_occurrences(peers)
        verify_quantified_subquery_parameter_inference(peers)
        verify_collated_projection_parameters(peers)
        verify_collated_parameter_coercion(peers)
        verify_collated_expression_parameters(peers)
        verify_temporal_random_parameters(peers)
        verify_activity_client_endpoint(peers)
        verify_activity_database_identity(peers)
        verify_activity_transaction_identity(peers)
        verify_activity_snapshot_horizon(peers)
        verify_collated_set_and_values_parameters(peers)
        verify_collated_assignment_parameters(peers)
        verify_derived_relation_parameter_slots(peers)
        verify_array_overload_inference(peers)
        verify_array_dimensions_and_cardinality(peers)
        verify_subscript_inference(peers)
        verify_jsonb_subscript_assignment(peers)
        verify_insert_subscript_assignment(peers)
        verify_numeric_overload_inference(peers)
        verify_numeric_alias_catalog(peers)
        verify_values_parameter_inference(peers)
        verify_set_operation_parameter_inference(peers)
        verify_limit_parameter_inference(peers)
        verify_type_category_ranking(peers)
        verify_native_scalar_binding(peers)
        verify_named_aggregate_shadowing(peers)
        verify_named_stored_routine_diagnostics(peers)
        verify_qualified_routine_lookup_diagnostics(peers)
        verify_aggregate_filter_lookup_order(peers)
        verify_native_routine_replacement(peers)
        verify_bootstrap_scalar_rename(peers)
        verify_native_aggregate_window_rename(peers)
        verify_native_replacement_rename(peers)
        verify_native_routine_relocation(peers)
        verify_native_aggregate_window_relocation(peers)
        verify_extended_empty_query(peers)
        verify_extended_routine_ddl(peers)
        verify_regprocedure_signature_limit(peers)
        verify_exact_native_regprocedure_lookup(peers)
        verify_routine_name_lookup_and_ddl(peers)
        verify_routine_savepoint(peers)
        verify_routine_savepoint_index_cascade(peers)
        verify_terminal_cursor_text_projection(peers)
        verify_spilled_binary_fetch_runs(peers)
        verify_native_signature_index_volatility(peers)
        verify_time_btree_support(peers)
        verify_timetz_btree_support(peers)
        verify_jsonb_btree_support(peers)
        verify_array_btree_support(peers)
        verify_interval_btree_support(peers)
        verify_datetime_btree_support(peers)
        verify_current_row_window_frames(peers)
        verify_routine_definitions(peers)
        verify_stored_routine_comments(peers)
        verify_array_search(peers)
        verify_array_edit(peers)
        verify_array_routine_collations(peers)
        verify_stored_column_collations(peers)
        verify_routine_default_collation_replay(peers)
        verify_native_routine_catalog_inventory(peers)
        verify_routine_parallel_metadata(peers)
        verify_routine_leakproof_metadata(peers)
        verify_routine_owner_transfer(ports)
        verify_typed_variadic_procedure(peers)
        verify_alter_routine_attributes(peers)
        verify_routine_planner_estimates(peers)
        verify_bound_native_lengths(peers)
        verify_scalar_routine_costs(peers)
        verify_routine_join_filter_cost(peers)
        verify_routine_identity_plans(peers)
        verify_routine_unused_scalar_arguments(peers)
        verify_portal_unary_integer_routine(peers)
        verify_routine_cost_scan_choice(peers)
        verify_routine_rename(peers)
        verify_routine_schema_change(peers)
        verify_moved_routine_overloads(peers)
        verify_routine_creation_schema(peers)
        verify_sql_standard_routine_bodies(peers)
        verify_sql_standard_routine_dml(peers)
        verify_sql_standard_routine_joined_dml(peers)
        verify_sql_standard_routine_row_assignment(peers)
        verify_sql_standard_routine_excluded_row(peers)
        verify_sql_standard_routine_column_drop(peers)
        verify_sql_standard_routine_mixed_cascade(peers)
        verify_sql_standard_routine_drop_roots(peers)
        verify_sql_standard_routine_index_cascade(peers)
        verify_routine_backed_indexes(peers)
        verify_inlineable_routine_index_volatility(peers)
        for volatility in ("STABLE", "IMMUTABLE"):
            verify_routine_index_omits_unused_arguments(peers, volatility)
        verify_routine_catalog_dependencies(peers)
        verify_routine_namespace_and_language_dependencies(peers)
        verify_routine_relation_catalog_dependencies(peers)
        verify_view_rule_catalog_dependencies(peers)
        verify_sql_standard_routine_column_type(peers)
        verify_network_btree_support(peers)
        verify_inet_hashes(peers)
        verify_stored_network_routines(peers)
        verify_native_signature_column_defaults(peers)
        verify_bytea_aggregate_lengths(peers)
        verify_fetch_with_ties(peers)
        verify_from_routine_materialization_boundary(peers)
        verify_offset_parameter_inference(peers)
        verify_boolean_parameter_inference(peers)
        verify_comparison_parameter_inference(peers)
        verify_json_predicate(peers)
        verify_starts_with_callable_resolution(peers)
        verify_builtin_parameter_metadata(peers)
        verify_lsn_arithmetic(peers)
        verify_numeric_lsn_conversion(peers)
        verify_named_portal_flush(peers)
        verify_named_portal_savepoint_recovery(peers)
        verify_unnamed_portal_lifecycle(peers)
        verify_extended_explain(peers)
        verify_extended_show(peers)
        print('binary-values: scalar Bind and DataRow C comparisons PASS', flush=True)
    finally:
        for p in peers:
            p.close()


if __name__ == '__main__':
    main([int(x) for x in sys.argv[1:]])
