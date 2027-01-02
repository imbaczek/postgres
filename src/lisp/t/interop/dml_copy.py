"""Client COPY options, exact frames, split input and rollback against the C server."""

from struct import pack

from binary_values import frame
from returning_portals import bind, cycle, describe, execute, parse
from subqueries import paired_statement as paired


HEADER = b"PGCOPY\n\xff\r\n\0" + bytes(8)
TRAILER = b"\xff\xff"


def binary_row(*fields):
    return pack("!h", len(fields)) + b"".join(
        pack("!i", -1) if field is None else pack("!i", len(field)) + field
        for field in fields)


def transfer(peer, sql, data=b"", *, step=0, fail=None):
    """Reply only after CopyInResponse. Preserve CopyData boundaries for comparison."""
    peer.socket.sendall(frame(b"Q", sql.encode() + b"\0"))
    result = []
    while True:
        kind, body = peer.receive()
        if kind == b"G":
            size = step or len(data) or 1
            payload = b"".join(frame(b"d", data[i:i+size]) for i in range(0, len(data), size))
            peer.socket.sendall(payload + (frame(b"f", fail) if fail is not None else frame(b"c", b"")))
        if kind == b"E":
            fields = peer.error_fields(body)
            body = (fields["C"], fields["M"]) if fail is not None else fields["C"]
        result.append((kind, body))
        if kind == b"Z":
            return result


def compare(peers, sql, data=b"", *, error=None, **options):
    results = [transfer(peer, sql, data, **options) for peer in peers]
    reference, native = results
    if reference != native:
        raise AssertionError((sql, data[:70], [str(response)[:500] for response in results]))
    if error:
        assert reference[-2] == (b"E", error), (sql, reference)
    else:
        assert reference[-2][0] == b"C" and reference[-2][1].startswith(b"COPY "), (sql, reference)
    return [body for kind, body in reference if kind == b"d"]


def check_exports(peers):
    paired(peers, 'CREATE TABLE export_copy(id int, s text, "Odd,Name" text)')
    paired(peers, """INSERT INTO export_copy VALUES
           (1,'one',''), (2,NULL,'n'), (3,'',NULL), (4,'hi,bye','"quotes"'),
           (5,'猫🙂','é'), (6,'line
two','A|B'), (-7,'\\.','\\N'), (8,'X','a!!b'), (9,'a'||chr(13)||'b','\\')""")
    raw = compare(peers, "COPY export_copy TO STDOUT")
    for option in ("(FORMAT text)", "WITH (FORMAT TEXT, HEADER false, ENCODING 'UTF-8')"):
        assert compare(peers, "COPY export_copy TO STDOUT " + option) == raw
    for option in ("CSV HEADER", "WITH CSV FORCE QUOTE *", "WITH CSV QUOTE AS '!' ESCAPE AS '|'",
                   "(FORMAT csv, HEADER, FORCE_QUOTE (id,s))", "(FORMAT csv, NULL 'X', ESCAPE '!')",
                   "USING DELIMITERS '|' WITH NULL AS 'X'", "(DELIMITER '-', HEADER, NULL 'N')",
                   "(FORMAT csv, QUOTE 'A', DELIMITER '1')", "(FORMAT csv, NULL '猫🙂')"):
        compare(peers, "COPY export_copy TO STDOUT " + option)
    compare(peers, 'COPY export_copy ("Odd,Name",id) TO STDOUT CSV HEADER FORCE QUOTE id')
    compare(peers, "COPY (SELECT id, id FROM export_copy) TO STDOUT (FORMAT CSV, FORCE_QUOTE (id))")
    fields = compare(peers, "COPY (SELECT s FROM export_copy ORDER BY id) TO STDOUT CSV")
    assert fields[0] == b'"\\."\n' and fields[2:4] == [b'\n', b'""\n'], fields
    header = compare(peers, """COPY (SELECT id AS "i,d",s AS "a b" FROM export_copy WHERE false)
                         TO STDOUT (FORMAT csv, HEADER, FORCE_QUOTE *)""")
    assert header == [b'"i,d",a b\n'], header
    compare(peers, "COPY export_copy TO STDOUT (FORMAT CSV, HEADER, FORCE_QUOTE *)")


def check_imports(peers):
    paired(peers, "CREATE TABLE import_copy(id int PRIMARY KEY, s text DEFAULT 'def', t varchar(3))")
    # UTF-8, quotes, delimiters, and LF/CRLF pairs split between frontend frames.
    csv = ('id,s,t\r\n1,"a,b",""\r\n2,,一\r\n3,"a""猫🙂\rb\nc",3\r\n'
           '4,a"b,c"d,Z\r\n5,\\.,.\r\n6,"",').encode()
    for step in (1, 2, 7, 0):
        compare(peers, "COPY import_copy FROM STDIN (FORMAT csv, HEADER match)", csv, step=step)
        rows = paired(peers, "SELECT * FROM import_copy ORDER BY id")
        assert rows == [["1", "a,b", ""], ["2", None, "一"], ["3", 'a"猫🙂\rb\nc', "3"],
                        ["4", "ab,cd", "Z"], ["5", "\\.", "."], ["6", "", None]], rows
        paired(peers, "DELETE FROM import_copy")
    compare(peers, """COPY import_copy(t,s,id) FROM STDIN
                   (FORMAT csv, NULL 'N', FORCE_NOT_NULL (s,t), FORCE_NULL (s), HEADER MATCH)""",
            b't,s,id\nN,N,1\n"N","N",2\n,,3\n', step=1)
    compare(peers, """COPY import_copy FROM STDIN
                   (FORMAT csv, DELIMITER '|', QUOTE '!', ESCAPE '#', DEFAULT 'x')""",
            b'4|!a#!b##c\nd!|#\r5|x|a\r', step=1)
    compare(peers, """COPY import_copy FROM STDIN (FORMAT text, DELIMITER '|', NULL 'X',
                   HEADER '2', DEFAULT 'd', ENCODING 'UTF8')""",
            b'skip\nany|columns\n6|a\\|b|X\n7|\\N|\\130\n8|d|v\n\\.\nignored\n', step=1)
    compare(peers, "COPY import_copy FROM STDIN CSV HEADER FORCE NOT NULL t",
            b'skip\n9,,\n', step=3)
    compare(peers, "COPY import_copy(id,t) FROM STDIN (FORMAT csv, HEADER, FORCE_NULL *)",
            b'id,t\n10,""\n', step=1)
    compare(peers, "COPY import_copy (id) FROM STDIN (HEADER MATCH)", b'id', step=1)
    # Removing a quote or decoding an escape must not repair broken UTF-8.
    for mode, data in (("text", b"\\xC3\xa9"), ("text", b"\xc3\\251"),
                       ("csv", b'\xc3""\xa9'), ("csv", b'"\xc3"\xa9')):
        compare(peers, f"COPY import_copy(s) FROM STDIN (FORMAT {mode})",
                data + b"\n", error="22021", step=1)
    compare(peers, "COPY import_copy FROM STDIN", b"11\tpending\ty\n\\.\n",
            fail=b"abort\0", error=("57014", "COPY from stdin failed: abort"))
    paired(peers, "BEGIN")
    for data, marker, value in ((b"abc\\", "", "abc"), (b"\\N\\", "", None),
                                (b"X\\", " (NULL 'X')", None), (b"\\", "", "")):
        compare(peers, "COPY import_copy(id,s) FROM STDIN" + marker, b"40\t" + data, step=1)
        assert paired(peers, "DELETE FROM import_copy WHERE id=40 RETURNING s") == [[value]]
    paired(peers, "ROLLBACK")
    assert paired(peers, "SELECT * FROM import_copy ORDER BY id") == [
        ["1", "N", "N"], ["2", None, "N"], ["3", "", ""], ["4", "a!b#c\nd", "#"],
        ["5", "def", "a"], ["6", "a|b", None], ["7", "N", "X"], ["8", "def", "v"],
        ["9", None, ""], ["10", "def", None]]


def check_defaults(peers):
    paired(peers, "CREATE SEQUENCE copy_ids")
    paired(peers, "CREATE TABLE copy_defaults(k bigint DEFAULT nextval('copy_ids') PRIMARY KEY, s text DEFAULT 'S')")
    compare(peers, "COPY copy_defaults FROM STDIN (FORMAT csv, DEFAULT 'D')",
            b'D,D\nD,"D"\n4,\nD,value\n', step=1)
    assert paired(peers, "SELECT * FROM copy_defaults ORDER BY k") == [
        ["1", "S"], ["2", "D"], ["3", "value"], ["4", None]]
    assert paired(peers, "SELECT nextval('copy_ids')") == [["4"]]


def check_column_lists(peers):
    paired(peers, "CREATE TABLE copy_fields(a int, b int, c int)")
    paired(peers, "ALTER TABLE copy_fields DROP COLUMN b")
    paired(peers, "CREATE VIEW copy_projection AS SELECT c AS a FROM copy_fields")
    paired(peers, "CREATE INDEX copy_fields_a ON copy_fields(a)")
    paired(peers, "CREATE SEQUENCE copy_counter")
    for direction in ("TO STDOUT", "FROM STDIN"):
        for cols, state in (("a,a,b", "42701"), ("b,a,a", "42703"), ("a,a,tableoid", "42701"),
                            ("a,tableoid,a", "42703"), ("a,copy_fields", "42703")):
            compare(peers, f"COPY copy_fields({cols}) {direction}", error=state)
    for direction, force in (("TO STDOUT", "FORCE_QUOTE"), ("FROM STDIN", "FORCE_NULL"),
                             ("FROM STDIN", "FORCE_NOT_NULL")):
        # Resolve the entire FORCE list before testing transfer membership.
        for cols, state in (("c", "42P10"), ("c,c", "42701"), ("c,b", "42703"),
                            ("a,a,b", "42701"), ("c,a,a", "42701")):
            compare(peers, f"COPY copy_fields(a) {direction} (FORMAT csv, {force} ({cols}))", error=state)
    for direction in ("FROM STDIN", "TO STDOUT"):
        for target, state in (("copy_fields_a", "42809"), ("copy_counter", "42809"),
                              ("copy_counter(last_value)", "42809"), ("copy_counter(b)", "42703"),
                              ("copy_projection", "42809"), ("copy_projection(a,a)", "42701"),
                              ("copy_projection(c)", "42703"), ("information_schema.tables(table_name)", "42809")):
            compare(peers, f"COPY {target} {direction}", error=state)
    compare(peers, "COPY copy_projection FROM STDIN BINARY", error="22P04")
    compare(peers, "COPY copy_projection FROM STDIN BINARY", HEADER + TRAILER, error="42809")
    compare(peers, "COPY (SELECT a, a FROM copy_projection) TO STDOUT CSV HEADER")
    compare(peers, "COPY (SELECT a FROM copy_projection) TO STDOUT CSV FORCE QUOTE missing", error="42703")
    paired(peers, "DROP VIEW copy_projection")
    paired(peers, "DROP SEQUENCE copy_counter")
    paired(peers, "DROP TABLE copy_fields")


def check_errors(peers):
    for direction, option, state in (
            ("FROM STDIN", "DELIMITER '猫'", "0A000"),
            ("TO STDOUT", "DELIMITER 'a'", "22023"),
            ("FROM STDIN", "DELIMITER ''", "0A000"),
            ("TO STDOUT", "DELIMITER '|', NULL 'x|'", "22023"),
            ("FROM STDIN", "NULL 'x', DEFAULT 'x'", "0A000"),
            ("TO STDOUT", "FORMAT csv, QUOTE ','", "22023"),
            ("FROM STDIN", "FORMAT csv, FORCE_QUOTE *", "0A000"),
            ("TO STDOUT", "FORMAT csv, FORCE_NULL *", "22023"),
            ("FROM STDIN", "FORMAT csv, FORCE_NOT_NULL (bad)", "42703"),
            ("FROM STDIN", "FORMAT csv, FORCE_NULL (s,s)", "42701"),
            ("TO STDOUT", "FORMAT csv, FORCE_QUOTE (t)", "42P10"),
            ("FROM STDIN", "HEADER -1", "22023"),
            ("TO STDOUT", "HEADER MATCH", "0A000"),
            ("FROM STDIN", "HEADER wat", "42601"),
            ("TO STDOUT", "FORMAT 'CSV'", "22023"),
            ("TO STDOUT", "FORMAT text, FORMAT csv", "42601"),
            ("FROM STDIN", "ENCODING 'notreal'", "22023")):
        compare(peers, f"COPY import_copy(id,s) {direction} WITH ({option})", error=state)
    for option, data, state in (
            ("HEADER MATCH", b"", "22P04"),
            ("HEADER MATCH", b"id,t,s\n", "22P04"),
            ("HEADER MATCH", b"id,s\n", "22P04"),
            ("HEADER MATCH", b"id,,t\n", "22P04"),
            ("HEADER FALSE", b'11,hi,\n12,"not closed\n', "22P04"),
            ("HEADER FALSE", b'11,a,b\r\n12,a,b\n', "22P04"),
            ("HEADER FALSE", b'11,a,b\n12,a,b\r', "22P04"),
            ("HEADER FALSE", b'11,good,x\n12,false,wide\n', "22001"),
            ("HEADER FALSE", b'11,ok,c\n12,\xff,c\n', "22021"),
            ("HEADER FALSE", b'11,ok,c\n12,"a\0",c\n', "22021"),
            ("HEADER FALSE", b'11,\xff"\n', "22021"),
            ("HEADER MATCH", b'id,\xc3"\n', "22021"),
            ("HEADER FALSE", b'11,ok,c\n1,dup,y\n', "23505"),
            ("HEADER FALSE", b'bad,ok,c,extra\n', "22P04"),
            ("HEADER FALSE", b'bad\n', "22P02"),
            ("DEFAULT 'X'", b'11,ok,X\n', "22P04")):
        compare(peers, "COPY import_copy FROM STDIN (FORMAT csv," + option + ")",
                data, error=state, step=1)
    for reason, error in (
            ("stop 猫\0".encode(), ("57014", "COPY from stdin failed: stop 猫")),
            (b"why\0extra", ("57014", "COPY from stdin failed: why")),
            (b"unterminated", ("08P01", "invalid string in message")),
            (b"", ("08P01", "invalid string in message")),
            (b"\xff\0", ("22021", 'invalid byte sequence for encoding "UTF8": 0xff'))):
        compare(peers, "COPY import_copy FROM STDIN CSV", b"11,pending,y\n", fail=reason, error=error)
    paired(peers, "BEGIN")
    paired(peers, "SAVEPOINT cp")
    compare(peers, "COPY import_copy FROM STDIN CSV", b'11,ok,x\nbad,x,y\n', error="22P02")
    paired(peers, "ROLLBACK TO cp")
    paired(peers, "COMMIT")
    assert paired(peers, "SELECT count(*) FROM import_copy") == [["10"]]


def check_extended(peers):
    query = "COPY (SELECT id,s FROM import_copy WHERE id<3 ORDER BY id) TO STDOUT CSV HEADER"
    for sql, types, args, data, error in (
            (query, (), [], None, None),
            ("COPY export_copy TO STDOUT WITH (FORMAT binary)", (), [], None, None),
            ("COPY export_copy TO STDOUT WITH (FORMAT json, FORCE_ARRAY)", (), [], None, None),
            ("COPY import_copy FROM STDIN BINARY", (), [], HEADER + TRAILER, None),
            ("COPY import_copy FROM STDIN (FORMAT csv)", (), [], b'44,ext,ok\n', None),
            ("COPY import_copy TO STDOUT (FORMAT thing)", (), [], None, "22023"),
            ("COPY missing_import FROM STDIN", (), [], None, "42P01"),
            ("COPY import_copy(id,id) FROM STDIN", (), [], None, "42701"),
            ("COPY import_copy(id,id) TO STDOUT", (), [], None, "42701"),
            ("COPY import_copy(id,id,missing) TO STDOUT", (), [], None, "42701"),
            ("COPY import_copy(id,id,missing) FROM STDIN", (), [], None, "42701"),
            ("COPY (SELECT $1::int) TO STDOUT", (23,), [b'2'], None, "42P02"),
            ("COPY (SELECT $1) TO STDOUT", (), [b'2'], None, "08P01")):
        requests = [parse(sql, types), describe(b"S"), bind([], args), describe(b"P"), execute()]
        if data is not None:
            requests += [frame(b"d", data), frame(b"c", b"")]
        responses = []
        for peer in peers:
            result = cycle(peer, requests)
            responses.append([(k, v[0] if k == b"E" else v) for k, v in result])
        ref, actual = responses
        assert ref == actual and [k for k, v in ref[:3]] == [b"1", b"t", b"n"], (sql, ref, actual)
        if error:
            assert ref[-2] == (b"E", error), ref
        else:
            assert ref[-2][0] == b"C", ref
    assert paired(peers, "SELECT s,t FROM import_copy WHERE id=44") == [["ext", "ok"]]


def check_binary_and_json(peers):
    paired(peers, "SET TIME ZONE 'UTC'")
    paired(peers, """CREATE TABLE copy_codec(
           id int primary key, big bigint, u uuid, ts timestamptz, fee numeric(14,3),
           flags boolean, s text, limited varchar(7), binaryval bytea, jsonval jsonb,
           v int[], d date, ft float8, fm float4, iv interval, jb json)""")
    paired(peers, """INSERT INTO copy_codec VALUES
           (7,-123456789012345,'11111111-2222-3333-4444-555555555555',
            '2021-08-03 22:05:04.12345+00',-15.93,true,'🐦,é','ab','\\x00ff',
            '{"z":"1", "a":[true,null]}',ARRAY[1,NULL,3],'2001-09-10','Infinity',
            -1.25,interval '1 day 1 minute','[1, 2]'),
           (8,NULL,NULL,NULL,NULL,false,'',NULL,NULL,NULL,NULL,NULL,5.25,NULL,NULL,NULL)""")
    sql = "COPY copy_codec TO STDOUT (FORMAT binary)"
    first, second, trailer = compare(peers, sql)
    assert first.startswith(HEADER) and trailer == TRAILER
    paired(peers, "TRUNCATE copy_codec")
    compare(peers, "COPY BINARY copy_codec FROM STDIN", first + second + trailer, step=1)
    assert compare(peers, sql) == [first, second, trailer]
    empty = "COPY (SELECT id,s FROM copy_codec WHERE false) TO STDOUT "
    assert compare(peers, empty + "BINARY") == [HEADER + TRAILER]
    assert compare(peers, empty + "(FORMAT JSON, FORCE_ARRAY)") == [b"[\n", b"]\n"]
    for mode in ("FORMAT JSON", "FORMAT JSON, FORCE_ARRAY"):
        for source in ("copy_codec", "export_copy", "(SELECT 1 AS a,2 AS a)"):
            compare(peers, f"COPY {source} TO STDOUT ({mode})")
    compare(peers, "COPY copy_codec FROM STDIN (FORMAT JSON)", error="22023")
    paired(peers, "RESET timezone")


def check_binary_input(peers):
    paired(peers, "CREATE TABLE copy_load(id int, s text DEFAULT 'def', t varchar(3))")
    sql = "COPY copy_load(id) FROM STDIN (FORMAT binary)"
    row = binary_row(pack("!i", 42))
    for data in (HEADER, HEADER + b"\x00", HEADER + row, HEADER + row + TRAILER,
                 HEADER[:11] + pack("!ii", 65535, 3) + b"ext" + row + TRAILER):
        compare(peers, sql, data, step=1)
    for data, state in (
            (b"", "22P04"), (b"x" + HEADER[1:], "22P04"),
            (HEADER[:11] + pack("!ii", 65536, 0), "22P04"),
            (HEADER[:-4] + pack("!i", -1), "22P04"),
            (HEADER[:-4] + pack("!i", 4) + b"x", "22P04"),
            (HEADER + row + TRAILER + b"x", "22P04"),
            (HEADER + row + row[:-1], "22P04"),
            (HEADER + b"\0\1\0\0\0", "22P04"),
            (HEADER + binary_row(None, None), "22P04"),
            (HEADER + pack("!hi", 1, -2), "22P04"),
            (HEADER + binary_row(b"abc"), "08P01"),
            (HEADER + binary_row(b"abcde"), "22P03")):
        compare(peers, sql, data, step=1, error=state)
    compare(peers, sql, HEADER + row + TRAILER, fail=b"abort\0",
            error=("57014", "COPY from stdin failed: abort"))
    assert paired(peers, "SELECT count(*) FROM copy_load WHERE id=42 AND s='def'") == [["3"]]
    sql = "COPY copy_load(t,id) FROM STDIN BINARY"
    for value, error in ((b"abc ", None), (b"abcd", "22001"), (b"\x00", "22021"), (b"\xff", "22021")):
        compare(peers, sql, HEADER + binary_row(value, None) + TRAILER, step=2, error=error)
    assert paired(peers, "SELECT t FROM copy_load WHERE id IS NULL") == [["abc"]]
    # A zero-column table still consumes one header and every remaining blank line.
    for name in ("id", "s", "t"):
        paired(peers, f"ALTER TABLE copy_load DROP COLUMN {name}")
    for fmt in ("text", "csv"):
        for data in (b"", b"\n\n"):
            compare(peers, f"COPY copy_load FROM STDIN (FORMAT {fmt}, HEADER MATCH)", data)
    assert paired(peers, "SELECT count(*) FROM copy_load") == [["6"]]


def check_binary_batches(peers):
    paired(peers, "CREATE TABLE copy_batch(id int PRIMARY KEY, b bytea, s text)")
    paired(peers, "SET work_mem = '64kB'")
    sql = "COPY copy_batch FROM STDIN BINARY"
    # The binary path does not charge line_buf bytes in CopyMultiInsertInfoStore.
    # Under work_mem pressure, conversion still precedes the buffered index error.
    rows = [binary_row(pack("!i", i), b"\x80\xff"*128, "🐦,é".encode()*40)
            for i in range(1100)]
    for count, state in ((999, "22P04"), (1000, "23505")):
        data = HEADER + rows[1] + b"".join(rows[1:count]) + b"\0\1"
        compare(peers, sql, data, step=65000, error=state)
    wide = bytes(range(256)) * 512
    data = (HEADER + binary_row(pack("!i", -1), wide, b"") + b"".join(rows)
            + binary_row(pack("!i", 1100), wide, b"") + TRAILER)
    compare(peers, sql, data, step=65000)
    frames = compare(peers, "COPY (SELECT * FROM copy_batch ORDER BY id) TO STDOUT BINARY")
    assert b"".join(frames) == data
    paired(peers, "RESET work_mem")


def check_index_errors(peers):
    paired(peers, "CREATE SEQUENCE copy_serial")
    paired(peers, """CREATE TABLE copy_constraints(
           id int PRIMARY KEY CHECK (id>0), label text DEFAULT 'x',
           n bigint DEFAULT nextval('copy_serial'))""")
    paired(peers, "INSERT INTO copy_constraints(id) VALUES(1)")
    sql = "COPY copy_constraints(id) FROM STDIN"
    compare(peers, sql, b"1\nbad\n", error="22P02")
    compare(peers, sql + " CSV", b"1\n-1\n", error="23514")
    compare(peers, sql + " BINARY", HEADER + binary_row(pack("!i", 1)) + binary_row(b"x"),
            error="08P01")
    compare(peers, sql, b"2\n3\n")
    # Aborted COPY still consumes sequence defaults exactly once per converted row.
    assert paired(peers, "SELECT id,label,n FROM copy_constraints ORDER BY id") == [
        ["1", "x", "1"], ["2", "x", "6"], ["3", "x", "7"]]
    paired(peers, "ALTER TABLE copy_constraints ALTER COLUMN n SET DEFAULT currval('copy_serial')")
    compare(peers, sql, b"1\nbad\n", error="23505")
    paired(peers, """CREATE TABLE copy_ranges(k bigint PRIMARY KEY, label text DEFAULT 'abc')
                     PARTITION BY RANGE(k)""")
    paired(peers, "CREATE TABLE copy_leaf(label text, k bigint NOT NULL)")
    paired(peers, "ALTER TABLE copy_ranges ATTACH PARTITION copy_leaf FOR VALUES FROM(0) TO(50)")
    sql = "COPY copy_ranges(k) FROM STDIN CSV"
    compare(peers, sql, b"1\n2\n")
    compare(peers, sql, b"1\ninvalid\n", error="22P02")
    compare(peers, sql, b"1\n50\n", error="23514")
    compare(peers, sql, b"1\n3\n", error="23505")
    assert paired(peers, "SELECT * FROM copy_leaf ORDER BY k") == [["abc", "1"], ["abc", "2"]]


def check_stop(peers):
    target = "COPY import_copy(id,s) FROM STDIN"
    for fmt, sep, verbosity in (("text", b"\t", "silent"), ("csv", b",", "verbose")):
        sql = target + f" (FORMAT {fmt}, ON_ERROR STOP, LOG_VERBOSITY {verbosity})"
        paired(peers, "BEGIN")
        paired(peers, "SAVEPOINT before_copy")
        data = b"41,added\nbad,failed\n42,unseen\n".replace(b",", sep)
        compare(peers, sql, data, step=1, error="22P02")
        paired(peers, "ROLLBACK TO before_copy")
        assert paired(peers, "SELECT id FROM import_copy WHERE id>=41") == []
        compare(peers, sql, b"41,ok\n".replace(b",", sep), step=1)
        assert paired(peers, "SELECT id,s FROM import_copy WHERE id>=41") == [["41", "ok"]]
        paired(peers, "ROLLBACK")
    compare(peers, target + " (ON_ERROR STOP, REJECT_LIMIT 1)", error="22023")
    compare(peers, "COPY import_copy TO STDOUT (ON_ERROR STOP)", error="22023")
    for mode in ("IGNORE", "SET_NULL"):
        # An unsupported policy must fail before asking the client for data.
        frames = transfer(peers[1], target + f" (ON_ERROR {mode})")
        assert frames == [(b"E", "0A000"), (b"Z", b"I")], frames


def check(peers):
    check_exports(peers)
    check_imports(peers)
    check_stop(peers)
    check_defaults(peers)
    check_column_lists(peers)
    check_errors(peers)
    check_extended(peers)
    check_binary_and_json(peers)
    check_binary_input(peers)
    check_binary_batches(peers)
    check_index_errors(peers)
    print("dml: text, CSV, binary and JSON COPY frames, split input and atomic failure PASS", flush=True)


def check_restart(peers):
    assert paired(peers, "SELECT count(*) FROM import_copy") == [["11"]]
    assert paired(peers, "SELECT s,t FROM import_copy WHERE id=4") == [["a!b#c\nd", "#"]]
    assert paired(peers, "SELECT count(*) FROM copy_defaults") == [["4"]]
    assert paired(peers, "SELECT count(*) FROM copy_batch") == [["1102"]]
    compare(peers, "COPY (SELECT * FROM copy_codec ORDER BY id) TO STDOUT BINARY")
