"""Client COPY options, exact frames, split input and rollback against the C server."""

from binary_values import frame
from returning_portals import bind, cycle, describe, execute, parse
from subqueries import paired_statement as paired


def transfer(peer, sql, data=b"", *, step=0, fail=False):
    """Reply only after CopyInResponse. Preserve CopyData boundaries for comparison."""
    peer.socket.sendall(frame(b"Q", sql.encode() + b"\0"))
    result = []
    while True:
        kind, body = peer.receive()
        if kind == b"G":
            size = step or len(data) or 1
            payload = b"".join(frame(b"d", data[i:i+size]) for i in range(0, len(data), size))
            peer.socket.sendall(payload + (frame(b"f", b"stop\0") if fail else frame(b"c", b"")))
        if kind == b"E":
            body = peer.error_fields(body)["C"]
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
    compare(peers, "COPY import_copy FROM STDIN CSV", b"11,pending,y\n", fail=True, error="57014")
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
            ("COPY import_copy FROM STDIN (FORMAT csv)", (), [], b'44,ext,ok\n', None),
            ("COPY import_copy TO STDOUT (FORMAT thing)", (), [], None, "22023"),
            ("COPY missing_import FROM STDIN", (), [], None, "42P01"),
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


def check(peers):
    check_exports(peers)
    check_imports(peers)
    check_defaults(peers)
    check_errors(peers)
    check_extended(peers)
    print("dml: COPY options, exact frames, split input and atomic failure PASS", flush=True)


def check_restart(peers):
    assert paired(peers, "SELECT count(*) FROM import_copy") == [["11"]]
    assert paired(peers, "SELECT s,t FROM import_copy WHERE id=4") == [["a!b#c\nd", "#"]]
    assert paired(peers, "SELECT count(*) FROM copy_defaults") == [["4"]]
