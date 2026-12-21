"""TX-03 regression: Parse establishes RR and Bind retains SELECT visibility.

Each completed protocol reply is the barrier for the other SQL session.
The disposable server and wire client come from command-complete.py.
"""
import importlib.util
from pathlib import Path
import struct
import time

spec = importlib.util.spec_from_file_location(
    "command_complete", Path(__file__).with_name("command-complete.py"))
wire = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wire)


class Connection(wire.Connection):
    def send(self, kind, body=b""):
        super().send(kind, body)

    def through(self, expected):
        while True:
            kind, body = self.receive()
            assert kind != b"E", self.error_fields(body)
            if kind == expected:
                return body

    def prepare(self, table, bind=True, statement="stmt", portal="portal"):
        self.send(b"P", statement.encode() + b"\0SELECT id FROM "
                  + table.encode() + b"\0" + struct.pack("!H", 0))
        if bind:
            self.bind(statement, portal)
        self.send(b"H")
        self.through(b"2" if bind else b"1")

    def bind(self, statement="stmt", portal="portal"):
        self.send(b"B", portal.encode() + b"\0" + statement.encode()
                  + b"\0" + struct.pack("!HHH", 0, 0, 0))

    def execute(self, portal="portal", *, raw=False, limit=0):
        self.send(b"E", portal.encode() + b"\0" + struct.pack("!I", limit))
        self.send(b"S")
        rows, commands, errors = [], [], []
        while True:
            kind, body = self.receive()
            if kind == b"D":
                rows.append(body if raw else self.data_row(body))
            elif kind == b"C":
                commands.append(body.rstrip(b"\0").decode())
            elif kind == b"E":
                errors.append(self.error_fields(body))
            elif kind == b"Z":
                return rows, commands, body, errors

    def close_portal(self, portal="portal"):
        self.send(b"C", b"P" + portal.encode() + b"\0")
        self.send(b"H")
        self.through(b"3")


def snapshot_count(server):
    output = server.control(
        '(format t "~%PIN-COUNT=~d~%" '
        '(sb-thread:with-mutex (pg::*snapshot-count-lock*) pg::*active-snapshots*))')
    return int(output.split("PIN-COUNT=")[-1].splitlines()[0])


def check_dml_bind(reader, writer):
    writer.query("CREATE TABLE portal_dml_target(id int)")
    writer.query("CREATE TABLE portal_dml_source(id int)")
    writer.query("INSERT INTO portal_dml_source VALUES (5)")
    writer.query("SET statement_timeout = '500ms'")
    for statement, sql, tag, blocked in (
            ("insert_rows", "INSERT INTO portal_dml_target SELECT id FROM portal_dml_source",
             "INSERT 0 2", ("portal_dml_target", "portal_dml_source")),
            ("update_rows", "UPDATE portal_dml_target SET id = id + 10",
             "UPDATE 2", ("portal_dml_target",)),
            ("delete_rows", "DELETE FROM portal_dml_target",
             "DELETE 2", ("portal_dml_target",))):
        reader.send(b"P", statement.encode() + b"\0" + sql.encode() + b"\0"
                    + struct.pack("!H", 0))
        # Sync releases Parse's transaction. Bind must establish its own protection.
        reader.send(b"S")
        reader.through(b"1")
        reader.through(b"Z")
        reader.bind(statement, "bound_dml")
        reader.send(b"H")
        reader.through(b"2")
        for table in blocked:
            assert writer.observe(f"DROP TABLE {table}") == ("error", "57014"), table
        if statement == "insert_rows":
            assert writer.query("SELECT id FROM portal_dml_target") == []
            writer.query("INSERT INTO portal_dml_source VALUES (6)")
        assert reader.execute("bound_dml") == ([], [tag], b"I", []), statement
    writer.query("DROP TABLE portal_dml_target, portal_dml_source")
    writer.query("RESET statement_timeout")


def check_repeatable_read_dml_bind(server, reader, writer):
    writer.query("CREATE TABLE bind_rr_target(id int)")
    writer.query("CREATE TABLE bind_rr_source(id int)")
    writer.query("INSERT INTO bind_rr_source VALUES (1)")
    reader.send(b"P", b"rr_insert\0INSERT INTO bind_rr_target "
                b"SELECT id FROM bind_rr_source\0" + struct.pack("!H", 0))
    reader.send(b"S")
    reader.through(b"1")
    assert reader.through(b"Z") == b"I"

    reader.query("SET statement_timeout='2s'")
    reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
    reader.bind("rr_insert", "rr_dml")
    reader.send(b"H")
    reader.through(b"2")
    writer.query("INSERT INTO bind_rr_source VALUES (2)")
    assert writer.query("SELECT id FROM bind_rr_target") == []

    marker = server.root / "truncate-waiting-for-bind-schema-lease"
    server.control("(defvar pg::*bind-test-wait* "
                   "(symbol-function 'pg::condition-wait-with-timeout))")
    try:
        server.control(
            "(setf (symbol-function 'pg::condition-wait-with-timeout) "
            "(lambda (queue mutex &optional deadline) (when (eq queue pg::*schema-lock-cv*) "
            f'(with-open-file (marker "{marker}" :direction :output '
            ':if-exists :supersede) (write-line "waiting" marker))) '
            "(funcall pg::*bind-test-wait* queue mutex deadline)))")
        writer.send(b"Q", b"TRUNCATE bind_rr_target\0")
        wire.wait_for_file(marker, server.process)
        assert reader.execute("rr_dml") == ([], ["INSERT 0 1"], b"T", [])
        assert reader.query("SELECT id FROM bind_rr_target") == [["1"]]
        reader.query("COMMIT")
        assert writer.through(b"C") == b"TRUNCATE TABLE\0"
        assert writer.through(b"Z") == b"I"
    finally:
        server.control("(setf (symbol-function 'pg::condition-wait-with-timeout) "
                       "pg::*bind-test-wait*)")
    reader.query("RESET statement_timeout")
    assert writer.query("SELECT id FROM bind_rr_target") == []

    reader.query("BEGIN ISOLATION LEVEL READ COMMITTED")
    reader.bind("rr_insert", "rc_dml")
    reader.send(b"H")
    reader.through(b"2")
    assert reader.observe(
        "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ"
    ) == ("error", "25001")
    reader.query("ROLLBACK")


def check_repeatable_read_select_bind(server, reader, writer):
    writer.query("CREATE TABLE bind_rr_select(id int)")
    writer.query("INSERT INTO bind_rr_select VALUES (1)")
    reader.prepare("bind_rr_select", bind=False, statement="rr_select")
    reader.send(b"S")
    assert reader.through(b"Z") == b"I"
    reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
    server.control("(defvar pg::*bind-test-admit-plan* "
                   "(symbol-function 'pg::call-with-admitted-select-plan))")
    try:
        server.control(
            "(setf (symbol-function 'pg::call-with-admitted-select-plan) "
            "(lambda (plan function) "
            "(assert (pg::backend-transaction-snapshot pg::*backend*)) "
            "(assert (pg::backend-holds-schema-read-lock-p)) "
            "(funcall pg::*bind-test-admit-plan* plan function)))")
        reader.bind("rr_select", "rr_select_portal")
        reader.send(b"H")
        reader.through(b"2")
    finally:
        server.control("(setf (symbol-function 'pg::call-with-admitted-select-plan) "
                       "pg::*bind-test-admit-plan*)")
    writer.query("INSERT INTO bind_rr_select VALUES (2)")
    assert reader.execute("rr_select_portal") == ([["1"]], ["SELECT 1"], b"T", [])
    reader.query("COMMIT")
    writer.query("TRUNCATE bind_rr_select")
    assert writer.query("SELECT id FROM bind_rr_select") == []


def check_read_committed_bind_after_truncate(server, reader, writer):
    writer.query("CREATE TABLE bind_rc_select(id int)")
    writer.query("INSERT INTO bind_rc_select VALUES (1)")
    reader.prepare("bind_rc_select", bind=False, statement="rc_select")
    reader.send(b"S")
    assert reader.through(b"Z") == b"I"
    writer.query("BEGIN")
    writer.query("TRUNCATE bind_rc_select")
    writer.query("INSERT INTO bind_rc_select VALUES (2)")
    marker = server.root / "bind-rc-before-admission"
    server.control("(defvar pg::*bind-rc-admit-plan* "
                   "(symbol-function 'pg::call-with-admitted-select-plan))")
    try:
        server.control(
            "(setf (symbol-function 'pg::call-with-admitted-select-plan) "
            "(lambda (plan function) "
            "(assert (null pg::*current-snapshot*)) "
            f'(with-open-file (marker "{marker}" :direction :output '
            ':if-exists :supersede) (write-line "waiting" marker)) '
            "(funcall pg::*bind-rc-admit-plan* plan function)))")
        reader.bind("rc_select", "rc_select_portal")
        reader.send(b"H")
        wire.wait_for_file(marker, server.process)
        writer.query("COMMIT")
        reader.through(b"2")
    finally:
        server.control("(setf (symbol-function 'pg::call-with-admitted-select-plan) "
                       "pg::*bind-rc-admit-plan*)")
    assert reader.execute("rc_select_portal") == ([["2"]], ["SELECT 1"], b"I", [])


def check_snapshot_read_only_transition(reader, writer):
    writer.query("CREATE TABLE export_transition(id int)")
    writer.query("INSERT INTO export_transition VALUES (1)")
    reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
    assert reader.query("SELECT id FROM export_transition") == [["1"]]
    writer.query("INSERT INTO export_transition VALUES (2)")
    writer.query("SET statement_timeout = '500ms'")
    assert writer.observe("CREATE TABLE export_schema_guard(id int)") == ("error", "57014")
    writer.query("RESET statement_timeout")
    reader.query("SET TRANSACTION READ ONLY")
    ((token,),) = reader.query("SELECT pg_export_snapshot()")
    writer.query("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
    writer.query(f"SET TRANSACTION SNAPSHOT '{token}'")
    reader.query("ROLLBACK")
    assert writer.query("SELECT id FROM export_transition") == [["1"]]
    writer.query("ROLLBACK")
    # TRUNCATE still works in a writable RR transaction with a snapshot.
    reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
    reader.query("SELECT 1")
    reader.query("TRUNCATE export_transition")
    reader.query("SET TRANSACTION READ ONLY")
    assert reader.observe("SELECT pg_export_snapshot()") == ("error", "25001")
    reader.query("ROLLBACK")
    assert writer.query("SELECT id FROM export_transition ORDER BY id") == [["1"], ["2"]]
    writer.query("DROP TABLE export_transition")


def check_sorted_volatile_projection(connection):
    rows = connection.query(
        "SELECT pg_create_logical_replication_slot('sort_slot','pgoutput') "
        "FROM (SELECT 2 AS k UNION ALL SELECT 1) AS source ORDER BY k LIMIT 1"
    )
    assert len(rows) == 1, rows
    assert connection.query(
        "SELECT slot_name FROM pg_replication_slots WHERE slot_name = 'sort_slot'"
    ) == [["sort_slot"]]
    connection.query("SELECT pg_drop_replication_slot('sort_slot')")

    connection.query("CREATE TABLE slot_sort_names(k int, label text)")
    connection.query("INSERT INTO slot_sort_names VALUES (2,'slot_discarded'),(1,'slot_retained')")
    sql = "SELECT pg_create_logical_replication_slot(label,$1) FROM slot_sort_names ORDER BY k LIMIT 1"
    connection.send(b"P", b"slotstmt\0" + sql.encode() + b"\0" + struct.pack("!HI", 1, 25))
    connection.send(
        b"B", b"slotportal\0slotstmt\0" + struct.pack("!HHI", 0, 1, 8)
        + b"pgoutput" + struct.pack("!H", 0)
    )
    connection.send(b"H")
    connection.through(b"2")
    rows, commands, status, errors = connection.execute("slotportal")
    assert len(rows) == 1 and not errors, (rows, commands, status, errors)
    assert connection.query(
        "SELECT slot_name FROM pg_replication_slots "
        "WHERE slot_name IN ('slot_discarded','slot_retained')"
    ) == [["slot_retained"]]
    connection.query("SELECT pg_drop_replication_slot('slot_retained')")

    connection.query("SET application_name = ''")
    assert connection.query(
        "SELECT set_config('application_name', current_setting('application_name') || label, false) "
        "FROM slot_sort_names ORDER BY k LIMIT 1"
    ) == [["slot_retained"]]
    assert connection.query("SHOW application_name") == [["slot_retained"]]
    connection.query("RESET application_name")


def check_sorted_file_projection(connection):
    connection.query("CREATE TABLE projection_order(a int)")
    connection.query("INSERT INTO projection_order VALUES (0), (2)")
    assert connection.query(
        "SELECT pg_read_binary_file('PG_VERSION', 0, a - 1, false) "
        "FROM projection_order ORDER BY a DESC LIMIT 1"
    ) == [[r"\x31"]]
    assert connection.observe(
        "SELECT pg_read_binary_file('PG_VERSION', 0, -1, false)"
    ) == ("error", "22023")


def check_ddl_skip_validation(connection):
    connection.query("CREATE TABLE index_collision(a int, j json)")
    connection.query("CREATE INDEX existing_index ON index_collision(a)")
    for name in ("index_collision", "existing_index"):
        assert connection.observe(
            f"CREATE INDEX IF NOT EXISTS {name} ON index_collision(missing)"
        ) == ("error", "42703")
        assert connection.observe(
            f"CREATE INDEX IF NOT EXISTS {name} ON index_collision(j)"
        ) == ("error", "42704")
        for statement in (
            f"CREATE INDEX IF NOT EXISTS {name} ON index_collision(a)",
            f"CREATE SEQUENCE IF NOT EXISTS {name}",
        ):
            connection.send(b"Q", statement.encode() + b"\0")
            notices, commands = [], []
            while True:
                kind, body = connection.receive()
                assert kind != b"E", connection.error_fields(body)
                if kind == b"N":
                    notices.append(connection.error_fields(body)["C"])
                elif kind == b"C":
                    commands.append(body)
                elif kind == b"Z":
                    break
            assert notices == ["42P07"], (statement, notices)
            assert commands == [(" ".join(statement.split()[:2]) + "\0").encode()]


def check_index_column_limit(connection):
    keys = ", ".join(["a"] * 32)
    connection.query(f"CREATE INDEX max_keys ON index_collision({keys})")
    for target in ("too_many_keys", "IF NOT EXISTS max_keys", "IF NOT EXISTS index_collision"):
        assert connection.observe(
            f"CREATE INDEX {target} ON index_collision({keys}, a)"
        ) == ("error", "54011")
        assert connection.observe(
            f"CREATE INDEX {target} ON missing_index_target({keys}, a)"
        ) == ("error", "42P01")

    columns = ", ".join(f"k{i} int" for i in range(33))
    keys = ", ".join(f"k{i}" for i in range(32))
    connection.query(f"CREATE TABLE max_constraint({columns}, UNIQUE ({keys}))")
    connection.query(f"CREATE TABLE constraint_target({columns})")
    for constraint in ("UNIQUE", "PRIMARY KEY"):
        assert connection.observe(
            f"CREATE TABLE oversize_constraint({columns}, {constraint} ({keys}, k32))"
        ) == ("error", "54011")
        assert connection.observe(
            f"ALTER TABLE constraint_target ADD {constraint} ({keys}, k32)"
        ) == ("error", "54011")


def check_repeated_inline_unique(connection):
    for table, clauses in (
            ("unnamed_inline", "UNIQUE NULLS NOT DISTINCT UNIQUE"),
            ("named_inline", "CONSTRAINT first_unique UNIQUE NULLS NOT DISTINCT "
             "CONSTRAINT second_unique UNIQUE")):
        connection.query(f"CREATE TABLE {table}(a int {clauses})")
        connection.query(f"INSERT INTO {table} VALUES (NULL)")
        assert connection.observe(
            f"INSERT INTO {table} VALUES (NULL)"
        ) == ("error", "23505")
    for name in ("first_unique", "second_unique"):
        assert connection.observe(
            f"CREATE INDEX {name} ON named_inline(a)"
        ) == ("error", "42P07")


def check_equivalent_inline_keys(connection):
    for table, clauses, surviving in (
            ("pk_unique", "PRIMARY KEY UNIQUE", "pk_unique_pkey"),
            ("mixed_pk", "PRIMARY KEY, UNIQUE (a)", "mixed_pk_pkey"),
            ("mixed_unique", "UNIQUE, PRIMARY KEY (a)", "mixed_unique_pkey"),
            ("mixed_repeated", "CONSTRAINT mixed_key UNIQUE, CONSTRAINT mixed_key UNIQUE (a)",
             "mixed_key"),
            ("mixed_transferred", "PRIMARY KEY, CONSTRAINT mixed_named UNIQUE (a)",
             "mixed_named"),
            ("named_pk", "PRIMARY KEY CONSTRAINT transferred UNIQUE", "transferred"),
            ("preferred_pk", "CONSTRAINT redundant UNIQUE CONSTRAINT preferred PRIMARY KEY",
             "preferred"),
            ("named_first", "CONSTRAINT named_first_key UNIQUE UNIQUE", "named_first_key"),
            ("named_last", "UNIQUE CONSTRAINT named_last_key UNIQUE", "named_last_key"),
            ("repeated_name", "CONSTRAINT same_key UNIQUE CONSTRAINT same_key UNIQUE",
             "same_key"),
            ("different_names", "CONSTRAINT retained_key UNIQUE CONSTRAINT redundant_key UNIQUE",
             "retained_key")):
        connection.query(f"CREATE TABLE {table}(a int {clauses})")
        assert connection.observe(f"INSERT INTO {table} VALUES (1), (1)") == ("error", "23505")
        connection.query(f"ALTER TABLE {table} DROP CONSTRAINT {surviving}")
        connection.query(f"INSERT INTO {table} VALUES (1), (1)")
        assert connection.query(f"SELECT count(*) FROM {table}") == [["2"]]

    connection.query("CREATE TABLE table_first(CONSTRAINT declared_first UNIQUE (a), "
                     "a int CONSTRAINT declared_second UNIQUE)")
    connection.query("ALTER TABLE table_first DROP CONSTRAINT declared_first")
    connection.query("INSERT INTO table_first VALUES (1), (1)")
    assert connection.query("SELECT count(*) FROM table_first") == [["2"]]

    assert connection.observe(
        "CREATE TABLE mixed_two_primary(a int PRIMARY KEY, PRIMARY KEY (a))"
    ) == ("error", "42P16")
    connection.query("CREATE TABLE mixed_distinct(a int UNIQUE, "
                     "CONSTRAINT mixed_not_distinct UNIQUE NULLS NOT DISTINCT (a))")
    connection.query("ALTER TABLE mixed_distinct DROP CONSTRAINT mixed_distinct_a_key")
    connection.query("INSERT INTO mixed_distinct VALUES (NULL)")
    assert connection.observe(
        "INSERT INTO mixed_distinct VALUES (NULL)"
    ) == ("error", "23505")

    connection.query("CREATE TABLE pk_distinct(a int PRIMARY KEY "
                     "CONSTRAINT pk_distinct_unique UNIQUE NULLS NOT DISTINCT)")
    connection.query("ALTER TABLE pk_distinct DROP CONSTRAINT pk_distinct_pkey")
    assert connection.observe("INSERT INTO pk_distinct VALUES (1), (1)") == ("error", "23505")


def assert_shared_plan(server, first, second, *, same_description=False, require_rescan=False):
    """Compare two live portals while their connection is paused after Bind."""
    def compare(field):
        test = f"(eq ({field} a) ({field} b))"
        return test if same_description else f"(not {test})"

    rescan = "(extended-select-execution-terminal-rescan (extended-select-execution-for b))"
    server.control(
        "(assert (loop for backend in (list-backends) "
        "   for state = (backend-extended-query-state backend) "
        "   for portals = (and state (extended-query-state-portals state)) "
        f'   for a = (and portals (gethash "{first}" portals)) '
        f'   for b = (and portals (gethash "{second}" portals)) '
        "   thereis (and a b "
        f"                {rescan if require_rescan else 't'} "
        f"                {compare('extended-portal-result-columns')} "
        f"                {compare('extended-portal-result-formats')} "
        "                (eq (extended-select-execution-plan (extended-select-execution-for a)) "
        "                         (extended-select-execution-plan (extended-select-execution-for b))))))")


def assert_scan_cached(server, name, cached):
    """Inspect the statement while the named portal is still bound."""
    server.control(
        "(assert (loop for backend in (list-backends) "
        "   for state = (backend-extended-query-state backend) "
        f'   for portal = (and state (gethash "{name}" (extended-query-state-portals state))) '
        "   thereis (and portal (eq (not (null (extended-statement-parameter-scan "
        f"                (extended-portal-statement portal)))) {'t' if cached else 'nil'}))))")


def check_literal_inputs(server, reader, writer):
    """Reconvert quoted keys and preserve SQL errors on a warm index scan."""
    for sql_type, first, second, invalid, code in (
        ("smallint", "1", "-32768", "32768", "22003"),
        ("bigint", "2147483648", "9223372036854775807", "9223372036854775808", "22003"),
        ("uuid", "12345678-1234-1234-1234-123456789abc", "87654321-4321-4321-4321-123456789abc", "bad", "22P02"),
        ("varchar(3)", "one", "é€😀", "one-more", None),
        ("text", "one", "two", "", None),
    ):
        writer.query(f"CREATE TABLE input_probe(k {sql_type} PRIMARY KEY, v int)")
        try:
            # Give the planner enough rows to choose the index over a heap scan.
            keys = (f"00000000-0000-0000-0000-{i:012d}" if sql_type == "uuid" else str(i)
                    for i in range(100, 600))
            writer.query("INSERT INTO input_probe VALUES " + ",".join(f"('{key}',0)" for key in keys))
            writer.query(f"INSERT INTO input_probe VALUES ('{first}',1),('{second}',2)")
            writer.query("ANALYZE input_probe")
            query = "SELECT v FROM input_probe WHERE k = "
            server.control("(setf *probe-template-hits* 0)")
            assert reader.query(query + f"'{first}'") == [["1"]]
            assert reader.query(query + f"'{second}'") == [["2"]]
            server.control("(assert (= 1 *probe-template-hits*))")
            if code:
                assert reader.observe(query + f"'{invalid}'") == ("error", code)
            else:
                assert reader.query(query + f"'{invalid}'") == []
            assert reader.query(query + "NULL") == []
            if sql_type == "bigint":
                query = "SELECT k FROM input_probe WHERE k = "
                server.control("(setf *probe-template-hits* 0)")
                assert reader.query(query + first) == [[first]]
                assert reader.query(query + second) == [[second]]
                server.control("(assert (= 1 *probe-template-hits*))")
                assert reader.query(query + invalid) == []
        finally:
            writer.query("DROP TABLE input_probe")


def check_literal_dml(server, reader, writer):
    """Reuse only the analysis of fixed assignments and a changing integer key."""
    writer.query("CREATE TABLE literal_write(k int, v int)")
    writer.query("CREATE UNIQUE INDEX literal_write_key ON literal_write(k)")
    writer.query("INSERT INTO literal_write VALUES (1, 10), (2, 20)")
    server.control("""
        (defparameter *write-analyses* 0)
        (defparameter *write-analyzer* #'analyze-dml-subqueries)
        (setf (symbol-function 'analyze-dml-subqueries)
              (lambda (ast &rest args)
                (when (equal (getf ast :table) "literal_write") (incf *write-analyses*))
                (apply *write-analyzer* ast args)))""")
    try:
        update = "UPDATE literal_write SET v=v+1 WHERE k="
        reader.query("BEGIN; " + update + "1; ROLLBACK")
        reader.query(update + "2")
        reader.query(update + "3")
        server.control("(assert (= *write-analyses* 1))")
        assert writer.query("SELECT * FROM literal_write ORDER BY k") == [["1", "10"], ["2", "21"]]
        reader.query(update + "2147483648")
        reader.query("UPDATE literal_write SET v=v+2 WHERE k=1")
        server.control("(assert (= *write-analyses* 3))")
        assert writer.query("SELECT * FROM literal_write ORDER BY k") == [["1", "12"], ["2", "21"]]
        reader.query("SET search_path = pg_catalog")
        try:
            assert reader.observe("UPDATE literal_write SET v=v+2 WHERE k=2") == ("error", "42P01")
        finally:
            reader.query("RESET search_path")
        writer.query("INSERT INTO literal_write VALUES (3, 2147483647)")
        reader.query(update + "1")
        assert reader.observe(update + "3") == ("error", "22003")
        assert reader.query("SELECT v FROM literal_write WHERE k=3") == [["2147483647"]]
        writer.query("DROP TABLE literal_write")
        writer.query("CREATE TABLE literal_write(v int, k bigint)")
        writer.query("INSERT INTO literal_write VALUES (30, 4294967296), (40, 4294967297)")
        server.control("(setf *write-analyses* 0)")
        delete = "DELETE FROM literal_write WHERE k="
        reader.query(delete + "4294967296")
        reader.query("BEGIN; " + delete + "4294967297; ROLLBACK")
        server.control("(assert (= *write-analyses* 1))")
        assert writer.query("SELECT * FROM literal_write") == [["40", "4294967297"]]
        writer.query("ALTER TABLE literal_write RENAME COLUMN k TO other")
        assert reader.observe(delete + "4294967297") == ("error", "42703")
    finally:
        server.control("(setf (symbol-function 'analyze-dml-subqueries) *write-analyzer*)")
        writer.query("DROP TABLE literal_write")


def check_unique_updates(server, reader, writer):
    """Keep the original index version for old snapshots and replay ambiguous probes."""
    server.control("""
        (defparameter *unique-update-counts* nil)
        (defparameter *unique-update-probe* #'try-inline-unique-update)
        (setf (symbol-function 'try-inline-unique-update)
              (lambda (&rest args)
                (let ((count (apply *unique-update-probe* args)))
                  (push count *unique-update-counts*)
                  count)))""")
    try:
        for width, key in (("smallint", -300), ("integer", 70000), ("bigint", 4294967296)):
            writer.query(f"CREATE TABLE versioned(k {width}, v bigint, label varchar(127))")
            writer.query("CREATE UNIQUE INDEX versioned_key ON versioned(k)")
            writer.query(f"INSERT INTO versioned VALUES ({key}, 10, 'first'), (2, 20, NULL)")
            update = "UPDATE versioned SET v=v+1 WHERE k="
            read = f"SELECT v,label FROM versioned WHERE k={key}"
            server.control("(setf *unique-update-counts* nil)")
            reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
            assert reader.query(read) == [["10", "first"]]
            writer.query(update + str(key))
            assert reader.query(read) == [["10", "first"]]
            assert writer.query(read) == [["11", "first"]]
            writer.query(update + str(key))
            assert writer.query(read) == [["12", "first"]]
            # The old version is still visible to this writer. Its replacement
            # requires a serialization failure even after a second update.
            assert reader.observe(update + str(key)) == ("error", "40001")
            reader.query("ROLLBACK")
            assert reader.query(read) == [["12", "first"]]
            writer.query(update + "3")
            writer.query("BEGIN; SAVEPOINT s")
            writer.query(update + "2")
            assert writer.query("SELECT v,label FROM versioned WHERE k=2") == [["21", None]]
            writer.query("ROLLBACK TO s; COMMIT")
            assert reader.query("SELECT v,label FROM versioned WHERE k=2") == [["20", None]]
            server.control("(assert (equal *unique-update-counts* '(1 0 nil 1 1)))")
            writer.query("BEGIN")
            writer.query(update + str(key))
            writer.query(update + str(key))
            assert writer.query(read) == [["14", "first"]]
            server.control("(assert (equal (subseq *unique-update-counts* 0 2) '(nil 1)))")
            writer.query("ROLLBACK")
            assert reader.query(read) == [["12", "first"]]
            assert writer.observe(f"UPDATE versioned SET k=2 WHERE k={key}") == ("error", "23505")
            assert reader.query(read) == [["12", "first"]]
            writer.query("DROP TABLE versioned")
        # A deleter active at snapshot capture has an XID below the upper
        # bound. Committing it later must not hide the old writer's target.
        writer.query("CREATE TABLE active_delete(k integer PRIMARY KEY, v integer)")
        writer.query("INSERT INTO active_delete VALUES (1, 0)")
        change = "UPDATE active_delete SET v=v+1 WHERE k=1"
        writer.query("BEGIN")
        writer.query(change)
        reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
        assert reader.query("SELECT v FROM active_delete WHERE k=1") == [["0"]]
        writer.query("COMMIT")
        server.control("(setf *unique-update-counts* nil)")
        assert reader.observe(change) == ("error", "40001")
        reader.query("ROLLBACK")
        server.control("(assert (equal *unique-update-counts* '(nil)))")
        assert reader.query("SELECT v FROM active_delete WHERE k=1") == [["1"]]
        writer.query("DROP TABLE active_delete")
        # Pin the oldest version while the chain crosses the writer-lock limit.
        writer.query("CREATE TABLE long_chain(k integer PRIMARY KEY, v integer)")
        writer.query("INSERT INTO long_chain VALUES (1, 0)")
        reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
        assert reader.query("SELECT v FROM long_chain WHERE k=1") == [["0"]]
        server.control("(setf *unique-update-counts* nil)")
        for _ in range(65):
            writer.query("UPDATE long_chain SET v=v+1 WHERE k=1")
        server.control("(assert (equal (subseq *unique-update-counts* 0 2) '(nil 1)))")
        assert reader.query("SELECT v FROM long_chain WHERE k=1") == [["0"]]
        reader.query("COMMIT")
        assert reader.query("SELECT v FROM long_chain WHERE k=1") == [["65"]]
        writer.query("DROP TABLE long_chain")
        # A miss in a partial index says nothing about excluded rows.
        writer.query("CREATE TABLE subset_keys(k integer, v integer)")
        writer.query("CREATE UNIQUE INDEX subset_key ON subset_keys(k) WHERE v > 0")
        writer.query("INSERT INTO subset_keys VALUES (1, -2)")
        writer.query("UPDATE subset_keys SET v=v+1 WHERE k=1")
        assert reader.query("SELECT v FROM subset_keys") == [["-1"]]
        writer.query("DROP TABLE subset_keys")
    finally:
        server.control("(setf (symbol-function 'try-inline-unique-update) *unique-update-probe*)")


def check_literal_versions(server, reader, writer, query):
    """Resolve both snapshots in the literal probe with one description each."""
    def lookup(expected, status):
        reader.send(b"Q", (query + "'1'").encode() + b"\0")
        kind, description = reader.receive()
        assert kind == b"T", (kind, description)
        kind, body = reader.receive()
        assert kind == b"D" and reader.data_row(body) == [expected], (kind, body)
        assert reader.receive() == (b"C", b"SELECT 1\0")
        assert reader.receive() == (b"Z", status)
        return description

    before = snapshot_count(server)
    reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
    description = lookup("12", b"T")
    writer.query("UPDATE literal_probe SET v = 90 WHERE k = 1")
    server.control("(setf *probe-handled* nil *probe-owned* nil)")
    assert lookup("12", b"T") == description
    # Simulate an ambiguous probe without changing the streaming scan.
    # Neither tentative row may escape ahead of the old snapshot's result.
    server.control("""
        (defparameter *saved-terminal-read* #'read-terminal-index-tid)
        (setf (symbol-function 'read-terminal-index-tid)
              (lambda (&rest args) (declare (ignore args)) (vector -1)))""")
    try:
        assert lookup("12", b"T") == description
    finally:
        server.control("(setf (symbol-function 'read-terminal-index-tid) *saved-terminal-read*)")
    reader.query("COMMIT")
    assert lookup("90", b"I") == description
    server.control("""
        (assert (equal *probe-handled* '(t nil t)))
        (assert (equal *probe-owned* '(nil nil nil)))""")
    assert snapshot_count(server) == before


def check_ordered_ranges(server, reader, writer):
    """Reopen the ordered query on every snapshot, including template hits."""
    query = "SELECT v FROM literal_probe WHERE k >= 77 AND k < 80 ORDER BY k DESC LIMIT 2"
    expected = [["90"], ["89"]]
    assert reader.query(query) == expected
    server.control("(setf *probe-template-hits* 0)")
    assert reader.query(query) == expected
    server.control("(assert (= 1 *probe-template-hits*))")
    # Each second execution should hit, including after a prior template hit.
    for limit in (1, 2, 1, 2):
        limited = query.replace("LIMIT 2", f"LIMIT {limit}")
        for _ in range(2):
            assert reader.query(limited) == expected[:limit]
    server.control("(assert (= 5 *probe-template-hits*))")
    assert reader.query(query.replace("DESC", "ASC")) == [["88"], ["89"]]
    assert reader.query(query.replace("LIMIT 2", "LIMIT 1")) == [["90"]]
    assert reader.query(query.replace("< 80", "< 79")) == [["89"], ["88"]]
    server.control("(assert (= 5 *probe-template-hits*))")
    reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
    for _ in range(2):
        assert reader.query(query) == expected
    server.control("(setf *probe-template-hits* 0)")
    writer.query("UPDATE literal_probe SET v = 99 WHERE k = 79")
    assert reader.query(query) == expected
    reader.query("COMMIT")
    assert reader.query(query) == [["99"], ["89"]]
    server.control("(assert (= 2 *probe-template-hits*))")
    reader.query("SET search_path = pg_catalog")
    assert reader.observe(query) == ("error", "42P01")
    server.control("(assert (= 2 *probe-template-hits*))")
    reader.query("RESET search_path")
    writer.query("UPDATE literal_probe SET v = 90 WHERE k = 79")

    # First plan a literal, then parameterize the one changing endpoint.
    # Include an empty interval and both traversal directions.
    for sql, bounds, rows in (
        ("k >= {} AND k < 80 ORDER BY k LIMIT 2", (75, 76, 80, 79), ([86, 87], [87, 88], [], [90])),
        ("k < {} ORDER BY k DESC LIMIT 2", (78, 79, 0, 80), ([88, 87], [89, 88], [], [90, 89])),
    ):
        server.control("(setf *probe-template-hits* 0 *probe-plans* nil)")
        for bound, result in zip(bounds, rows):
            statement = "SELECT v FROM literal_probe WHERE " + sql.format(bound)
            assert reader.query(statement) == [[str(value)] for value in result], statement
        server.control("""
            (assert (= 2 *probe-template-hits*))
            (assert (eq (first *probe-plans*) (third *probe-plans*)))
            (assert (not (eq (first *probe-plans*) (fourth *probe-plans*))))""")
    # The second comparison is a residual, so it cannot become a scan key.
    server.control("(setf *probe-template-hits* 0)")
    for bound in (100, 89, 88):
        sql = f"SELECT k FROM literal_probe WHERE k >= 77 AND v < {bound} ORDER BY k LIMIT 2"
        assert reader.query(sql) == [[str(k)] for k in (77, 78) if k + 11 < bound]
    # Arithmetic residuals can throw on rows skipped by an ordered LIMIT.
    # Only an exact repeat can reuse such a plan.
    for bound, result in ((75, "75"), (76, "77"), (77, "77")):
        sql = f"SELECT k FROM literal_probe WHERE k >= {bound} AND v % 2 = 0 ORDER BY k LIMIT 1"
        assert reader.query(sql) == [[result]]
    server.control("(assert (zerop *probe-template-hits*))")
    assert reader.query(sql) == [["77"]]
    server.control("(assert (= 1 *probe-template-hits*))")
    for predicate in ("k >= {}::int", "{} <= k"):
        for bound in (73, 74, 75):
            sql = f"SELECT k FROM literal_probe WHERE {predicate.format(bound)} ORDER BY k LIMIT 1"
            assert reader.query(sql) == [[str(bound)]]
    server.control("(assert (= 1 *probe-template-hits*))")


def check_literal_ranges(server, reader, writer):
    """Only identical integer ranges may reuse both the plan and admission."""
    filtered = "FROM literal_probe WHERE k >= 77 AND k < 80 AND v % 2 = 0"
    count = "SELECT count(*) " + filtered
    server.control("(setf *probe-plans* nil *probe-template-hits* 0)")
    reader.query("BEGIN ISOLATION LEVEL REPEATABLE READ")
    assert reader.query(count) == [["2"]]
    writer.query("UPDATE literal_probe SET v = 90 WHERE k = 78")
    assert reader.query(count) == [["2"]]
    reader.query("COMMIT")
    assert reader.query(count) == [["3"]]
    server.control("""
        (assert (= 2 *probe-template-hits*))
        (assert (= 3 (length *probe-plans*)))
        (assert (every (lambda (plan) (eq plan (first *probe-plans*))) *probe-plans*))""")
    assert reader.query(count.replace("< 80", "< 79")) == [["2"]]
    assert reader.query(count.replace("% 2", "% 3")) == [["2"]]
    project = "SELECT k " + filtered
    for _ in range(2):
        assert sorted(reader.query(project)) == [["77"], ["78"], ["79"]]
    server.control("(assert (= 3 *probe-template-hits*))")
    reader.query("SET search_path = pg_catalog")
    assert reader.observe(project) == ("error", "42P01")
    reader.query("RESET search_path")
    assert reader.query(count) == [["3"]]
    writer.query("ANALYZE literal_probe")
    assert reader.query(count) == [["3"]]
    server.control("(assert (= 3 *probe-template-hits*))")
    # Neither a changing range nor a new point key should evict the other plan.
    point = "SELECT v FROM literal_probe WHERE k = "
    assert reader.query(point + "77") == [["88"]]
    assert reader.query(count) == [["3"]]
    assert reader.query(count.replace("< 80", "< 79")) == [["2"]]
    assert reader.query(point + "78") == [["90"]]
    server.control("(assert (= 5 *probe-template-hits*))")
    writer.query("UPDATE literal_probe SET v = 89 WHERE k = 78")
    assert reader.query(count) == [["2"]]
    return count


def check_simple_scan(server, reader, writer):
    """Reuse a plan across literals while resolving every value and admission anew."""
    # Background VACUUM can advance the catalog generation between hits.
    # The explicit ANALYZE and DROP INDEX below drive invalidation here.
    writer.query("CREATE TABLE literal_probe(k int, v int) WITH (autovacuum_enabled=false)")
    writer.query("CREATE UNIQUE INDEX literal_key ON literal_probe(k)")
    writer.query("INSERT INTO literal_probe VALUES " +
                 ",".join(f"({i},{i + 11})" for i in range(500)))
    writer.query("ANALYZE literal_probe")
    query = "SELECT v FROM literal_probe WHERE k = "
    server.control("""
        (defparameter *probe-plans* nil)
        (defparameter *probe-keys* nil)
        (defparameter *probe-owned* nil)
        (defparameter *probe-handled* nil)
        (defparameter *probe-activity* nil)
        (defparameter *probe-template-hits* 0)
        (defparameter *probe-prepare* (symbol-function 'prepare-simple-scan-result))
        (defparameter *probe-row* (symbol-function 'probe-terminal-index-row))
        (setf (symbol-function 'prepare-simple-scan-result)
              (lambda (&rest args)
                (unless (second args) (incf *probe-template-hits*))
                (multiple-value-bind (plan targets columns simple admitted) (apply *probe-prepare* args)
                  (push plan *probe-plans*)
                  (values plan targets columns simple admitted)))
              (symbol-function 'probe-terminal-index-row)
              (lambda (table index layout slot value)
                (push value *probe-keys*)
                (push (not (null *query-execution-owner*)) *probe-owned*)
                (push (backend-activity-query *backend*) *probe-activity*)
                (multiple-value-bind (row handled) (funcall *probe-row* table index layout slot value)
                  (push handled *probe-handled*)
                  (values row handled))))""")
    try:
        check_literal_inputs(server, reader, writer)
        server.control("(setf *probe-plans* nil *probe-keys* nil *probe-owned* nil *probe-template-hits* 0)")
        assert reader.query(query + "'1'") == [["12"]]
        assert reader.query(query + "'2'") == [["13"]]
        assert reader.query(query + "'700'") == []
        server.control("""
            (assert (= 3 (length *probe-plans*)))
            (assert (= 2 *probe-template-hits*))
            (assert (equal *probe-keys* '(700 2)))
            (assert (equal *probe-owned* '(nil nil)))
            (assert (every (lambda (plan) (eq plan (first *probe-plans*))) *probe-plans*))""")
        # Activity text differs for each batched statement. Reuse the plan,
        # but observe writes made by an earlier command in the same message.
        assert reader.query("BEGIN; UPDATE literal_probe SET v = 81 WHERE k = 3; "
                            + query + "'3'; ROLLBACK") == [["81"]]
        assert reader.query("BEGIN; " + query + "'4'; COMMIT") == [["15"]]
        server.control("""
            (assert (= 4 *probe-template-hits*))
            (assert (equal *probe-keys* '(4 3 700 2)))
            (assert (equal (first *probe-activity*) "SELECT v FROM literal_probe WHERE k = '4'"))
            (assert (equal (second *probe-activity*) "SELECT v FROM literal_probe WHERE k = '3'"))""")
        assert reader.query(query + "'3'") == [["14"]]
        assert reader.observe(query + "'2147483648'") == ("error", "22003")
        assert reader.query(query + "2147483648") == []
        server.control("(setf *probe-template-hits* 0)")
        assert reader.query("SELECT k FROM literal_probe WHERE k = 6; "
                            "SELECT k FROM literal_probe WHERE k = 7") == [["6"], ["7"]]
        server.control("(assert (= 1 *probe-template-hits*))")
        check_literal_versions(server, reader, writer, query)
        assert reader.query(query + "'2'") == [["13"]]
        assert reader.query(query + "'1'") == [["90"]]
        assert reader.query("SELECT v, k, v FROM literal_probe WHERE k = '1'") == [["90", "1", "90"]]
        assert reader.query("SELECT v, k, v FROM literal_probe WHERE k = '2'") == [["13", "2", "13"]]
        assert reader.query("SELECT k FROM literal_probe WHERE k = '1'") == [["1"]]
        # Grow past the sequential-scan crossover for ranges and expression keys.
        for start in range(500, 4000, 500):
            writer.query("INSERT INTO literal_probe VALUES " +
                         ",".join(f"({i},{i + 11})" for i in range(start, start + 500)))
        writer.query("ANALYZE literal_probe")
        check_ordered_ranges(server, reader, writer)
        count = check_literal_ranges(server, reader, writer)
        writer.query("DROP INDEX literal_key")
        assert reader.query(count) == [["2"]]
        server.control("(assert (= 5 *probe-template-hits*))")
        writer.query("INSERT INTO literal_probe VALUES (1, 91)")
        assert sorted(reader.query(query + "'1'")) == [["90"], ["91"]]
        writer.query("CREATE INDEX literal_abs ON literal_probe(abs(k)) WHERE v < 100")
        writer.query("ANALYZE literal_probe")
        server.control("(setf *probe-plans* nil *probe-template-hits* 0)")
        probe = "SELECT v FROM literal_probe WHERE abs(k) = {} AND v < {}"
        assert sorted(reader.query(probe.format(1, 100))) == [["90"], ["91"]]
        assert reader.query(probe.format(2, 100)) == [["13"]]
        assert reader.query(probe.format(700, 100)) == []
        server.control("""
            (assert (= 2 *probe-template-hits*))
            (assert (= 3 (length *probe-plans*)))
            (assert (every (lambda (plan) (eq plan (first *probe-plans*))) *probe-plans*))""")
        assert reader.query(probe.format(1, 91)) == [["90"]]
        server.control("(assert (not (eq (first *probe-plans*) (second *probe-plans*))))")
        # A weaker bound cannot use the partial index.
        assert reader.query(probe.format(100, 120)) == [["111"]]
        server.control("(assert (= 4 (length *probe-plans*)))")
        reverse = "SELECT v FROM literal_probe WHERE v < 100 AND {}::bigint = abs(k)"
        assert reader.query(reverse.format(2)) == [["13"]]
        assert reader.query(reverse.format(3)) == [["14"]]
        server.control("""
            (assert (= 3 *probe-template-hits*))
            (assert (= 6 (length *probe-plans*)))
            (assert (eq (first *probe-plans*) (second *probe-plans*)))""")
        # A new cast width, an out-of-range value and a different projection
        # must all go through analysis, even with an unchanged physical key.
        narrow = reverse.replace("bigint", "smallint")
        assert reader.query(narrow.format(2)) == [["13"]]
        assert reader.observe(narrow.format(32768)) == ("error", "22003")
        assert reader.query(narrow.replace("SELECT v", "SELECT k").format(3)) == [["3"]]
        server.control("(assert (= 3 *probe-template-hits*))")
        assert reader.query(probe.format(2, 100)) == [["13"]]
        reader.query("SET search_path = pg_catalog")
        assert reader.observe(probe.format(2, 100)) == ("error", "42P01")
        reader.query("SET search_path TO public, pg_catalog")
        assert reader.query(probe.format(2, 100)) == [["13"]]
        assert reader.query(probe.format(3, 100)) == [["14"]]
        writer.query("CREATE FUNCTION public.abs(int) RETURNS int LANGUAGE sql AS $$SELECT 90$$")
        try:
            assert reader.query(probe.format(3, 100)) == []
            reader.query("SET search_path TO pg_catalog, public")
            assert reader.query(probe.format(3, 100)) == [["14"]]
            assert reader.query(probe.format(2, 100)) == [["13"]]
            reader.query("SET search_path TO public, pg_catalog")
            assert reader.query(probe.format(2, 100)) == []
        finally:
            writer.query("DROP FUNCTION public.abs(int)")
            reader.query("RESET search_path")
        writer.query("UPDATE literal_probe SET v = 99 WHERE k = 2")
        assert reader.query(probe.format(2, 91)) == []
        assert reader.query(probe.format(2, 100)) == [["99"]]
        writer.query("DROP INDEX literal_abs")
        writer.query("INSERT INTO literal_probe VALUES (-2, 77)")
        assert sorted(reader.query(probe.format(2, 100))) == [["77"], ["99"]]
    finally:
        server.control("""
            (setf (symbol-function 'prepare-simple-scan-result) *probe-prepare*
                  (symbol-function 'probe-terminal-index-row) *probe-row*)
            (makunbound '*probe-plans*)
            (makunbound '*probe-template-hits*)
            (makunbound '*probe-keys*)
            (makunbound '*probe-owned*)
            (makunbound '*probe-handled*)
            (makunbound '*probe-prepare*)
            (makunbound '*probe-row*)""")
        writer.query("DROP TABLE literal_probe")


def check_partial_scan_fallback(server, reader, writer):
    """Reject the chosen partial index at admission, after predicate pruning."""
    writer.query("CREATE TABLE partial_probe(id int, flag int)")
    writer.query("CREATE FUNCTION keep_probe(v int) RETURNS bool LANGUAGE SQL IMMUTABLE RETURN v = 0")
    writer.query("INSERT INTO partial_probe VALUES " +
                 ",".join(f"({i},{i % 10})" for i in range(1000)))
    writer.query("CREATE INDEX partial_probe_ix ON partial_probe(id) WHERE keep_probe(flag)")
    # This index proves the entire WHERE clause of the count query.
    writer.query("CREATE FUNCTION probe_key(v int) RETURNS int LANGUAGE SQL IMMUTABLE RETURN v + 1")
    writer.query("CREATE INDEX partial_key_ix ON partial_probe(probe_key(flag)) WHERE probe_key(flag) = 1")
    writer.query("ANALYZE partial_probe")
    base = "SELECT id FROM partial_probe WHERE keep_probe(flag)"
    ordered = base + " AND id >= 950 ORDER BY id DESC"
    expected = [[str(i)] for i in range(990, 949, -10)]
    cases = [(ordered, expected), (ordered + " LIMIT 3", expected[:3]),
             ("SELECT * FROM (" + ordered + ") p", expected),
             ("SELECT count(*) FROM partial_probe WHERE probe_key(flag) = 1", [["100"]])]
    for sql, rows in cases:
        assert reader.query(sql) == rows
    server.control("""
        (defparameter *probe-check* #'revalidate-select-relation)
        (defparameter *probe-rejections* 0)
        (setf (symbol-function 'revalidate-select-relation)
              (lambda (spec toast nodes)
                (and (funcall *probe-check* spec toast nodes)
                     (if (select-reader-index spec) (progn (incf *probe-rejections*) nil) t))))""")
    try:
        for count, (sql, rows) in enumerate(cases, 1):
            assert reader.query(sql) == rows, sql
            server.control(f"(assert (= *probe-rejections* {count}))")
    finally:
        server.control("""
            (setf (symbol-function 'revalidate-select-relation) *probe-check*)
            (makunbound '*probe-check*)
            (makunbound '*probe-rejections*)""")
        writer.query("DROP TABLE partial_probe")
        writer.query("DROP FUNCTION keep_probe(int)")
        writer.query("DROP FUNCTION probe_key(int)")


def check_parameter_plan(server, reader, writer):
    """Live portals share a plan but retain independent snapshots, parameters and formats."""
    writer.query("CREATE TABLE probe_rows(k bigint, v integer)")
    writer.query("CREATE UNIQUE INDEX probe_idx ON probe_rows(k)")
    writer.query("INSERT INTO probe_rows VALUES " +
                 ",".join(f"({i},{i + 10})" for i in range(500)))
    writer.query("ANALYZE probe_rows")
    reader.socket.sendall(wire.parse("SELECT v FROM probe_rows WHERE k = $1", (20,), b"probe")
                          + wire.frame(b"S", b""))
    reader.through(b"1")
    reader.through(b"Z")

    def bind(name, value, results=()):
        reader.socket.sendall(wire.bind((str(value).encode(),), results=results,
                                        statement=b"probe", portal=name.encode())
                              + wire.frame(b"H", b""))
        reader.through(b"2")

    def check_format(portal, fmt):
        reader.send(b"D", b"P" + portal.encode() + b"\0")
        reader.send(b"H")
        description = reader.through(b"T")
        assert description.startswith(b"\0\1v\0") and description[-2:] == struct.pack("!H", fmt), description

    def check_scope(name, deferred):
        server.control(
            "(assert (loop for backend in (list-backends) "
            " for state = (backend-extended-query-state backend) "
            f' for portal = (and state (gethash "{name}" (extended-query-state-portals state))) '
            " for execution = (and portal (extended-select-execution-for portal)) "
            " for owner = (and execution (extended-select-execution-owner execution)) "
            " thereis (and owner (query-execution-owner-snapshot owner) "
            f" (eq (null (query-execution-owner-temp-owner owner)) {'t' if deferred else 'nil'}))))")

    reader.query("BEGIN")
    bind("earlier", 1)
    bind("old_snapshot", 3)
    bind("absent", 999)
    bind("binary_hit", 4, (1,))
    check_scope("binary_hit", True)
    bind("bounded", 5)
    check_scope("bounded", True)
    assert reader.execute("bounded", limit=1) == ([["15"]], [], b"T", [])
    check_scope("bounded", False)
    assert reader.execute("bounded") == ([], ["SELECT 0"], b"T", [])
    writer.query("DELETE FROM probe_rows WHERE k = 3")
    bind("deleted", 3)
    # Verify both successful and invisible singleton probes bypass the
    # streaming iterator. Keep the two Bind snapshots live at the same time.
    server.control("""
        (defparameter *probe-saved* (symbol-function 'probe-terminal-index-row))
        (defparameter *probe-outcomes* nil)
        (setf (symbol-function 'probe-terminal-index-row)
              (lambda (&rest args)
                (multiple-value-bind (row handled) (apply *probe-saved* args)
                  (push (cond ((not handled) :fallback) (row :hit) (t :miss)) *probe-outcomes*)
                  (values row handled))))""")
    try:
        assert reader.execute("deleted") == ([], ["SELECT 0"], b"T", [])
        assert reader.execute("old_snapshot") == ([["13"]], ["SELECT 1"], b"T", [])
        assert reader.execute("absent") == ([], ["SELECT 0"], b"T", [])
        assert reader.execute("binary_hit", raw=True) == (
            [struct.pack("!Hii", 1, 4, 14)], ["SELECT 1"], b"T", [])
        check_scope("binary_hit", True)
        # A deleted predecessor must not force a streaming scan. Keep the
        # Bind snapshots across a later replacement and a second deletion.
        writer.query("INSERT INTO probe_rows VALUES (3, 300)")
        bind("reinserted", 3)
        writer.query("UPDATE probe_rows SET v=301 WHERE k=3")
        bind("replaced", 3, (1,))
        writer.query("DELETE FROM probe_rows WHERE k=3")
        bind("gone", 3)
        assert reader.execute("gone") == ([], ["SELECT 0"], b"T", [])
        assert reader.execute("replaced", raw=True) == (
            [struct.pack("!Hii", 1, 4, 301)], ["SELECT 1"], b"T", [])
        assert reader.execute("reinserted") == ([["300"]], ["SELECT 1"], b"T", [])
        for portal in ("gone", "replaced", "reinserted"):
            check_scope(portal, True)
        server.control("(assert (equal *probe-outcomes* '(:hit :hit :miss :hit :miss :hit :miss)))")
    finally:
        server.control("(setf (symbol-function 'probe-terminal-index-row) *probe-saved*)")
    writer.query("UPDATE probe_rows SET v = v + 100 WHERE k IN (1, 2)")
    bind("again", 1)
    bind("later", 2, (1,))
    bind("explicit", 2, (0,))
    assert_shared_plan(server, "earlier", "again", same_description=True)
    assert_shared_plan(server, "earlier", "later")
    for portal, fmt in (("earlier", 0), ("again", 0), ("later", 1), ("explicit", 0)):
        check_format(portal, fmt)
    assert reader.execute("later", raw=True) == ([struct.pack("!Hii", 1, 4, 112)], ["SELECT 1"], b"T", [])
    assert reader.execute("again") == ([["111"]], ["SELECT 1"], b"T", [])
    assert reader.execute("explicit") == ([["112"]], ["SELECT 1"], b"T", [])
    assert reader.execute("earlier") == ([["11"]], ["SELECT 1"], b"T", [])
    reader.query("COMMIT")
    for sql, cached in (("DROP INDEX probe_idx", False), ("CREATE INDEX probe_idx ON probe_rows(k)", True)):
        writer.query(sql)
        bind("changed", 1)
        assert_scan_cached(server, "changed", cached)
        assert reader.execute("changed") == ([["111"]], ["SELECT 1"], b"I", [])
    writer.query("DROP TABLE probe_rows")
    writer.query("CREATE TABLE probe_rows(k bigint PRIMARY KEY, v integer)")
    writer.query("INSERT INTO probe_rows VALUES " +
                 ",".join(f"({i},{i + 41})" for i in range(500)))
    writer.query("ANALYZE probe_rows")
    reader.query("BEGIN")
    bind("binary_first", 1, (1,))
    bind("replaced", 1)
    assert_shared_plan(server, "binary_first", "replaced")
    check_format("binary_first", 1)
    check_format("replaced", 0)
    assert reader.execute("replaced") == ([["42"]], ["SELECT 1"], b"T", [])
    assert reader.execute("binary_first", raw=True) == ([struct.pack("!Hii", 1, 4, 42)], ["SELECT 1"], b"T", [])
    reader.query("COMMIT")
    # Inject cancellation after DataRow, where an iterator would poll for EOF.
    bind("cancel_hit", 1)
    server.control("""
        (defparameter *saved-row-send* (symbol-function 'send-materialized-portal-row))
        (setf (symbol-function 'send-materialized-portal-row)
              (lambda (&rest args)
                (apply *saved-row-send* args)
                (setf (backend-cancel-pending *backend*) t)))""")
    try:
        rows, commands, status, errors = reader.execute("cancel_hit")
        assert (rows, commands, status) == ([["42"]], [], b"I"), (rows, commands, status)
        assert [error["C"] for error in errors] == ["57014"], errors
    finally:
        server.control("(setf (symbol-function 'send-materialized-portal-row) *saved-row-send*)")
    assert reader.query("SELECT 1") == [["1"]]


def check_toast_parameter_plan(server, reader, writer):
    """A warm Bind must retain the TOAST index for lease acquisition at Execute."""
    writer.query("CREATE TABLE toast_probes(k integer PRIMARY KEY, v text)")
    writer.query("ALTER TABLE toast_probes ALTER COLUMN v SET STORAGE EXTERNAL")
    writer.query("INSERT INTO toast_probes VALUES " +
                 ",".join(f"({i},'short')" for i in range(500)))
    value = "abcdefghijk" * 1000
    writer.query(f"INSERT INTO toast_probes VALUES (500,'{value}')")
    writer.query("ANALYZE toast_probes")
    reader.query("BEGIN")
    reader.socket.sendall(wire.parse("SELECT v FROM toast_probes WHERE k = $1", (23,), b"toast")
                          + wire.bind((b"1",), statement=b"toast", portal=b"small")
                          + wire.bind((b"500",), statement=b"toast", portal=b"external")
                          + wire.frame(b"H", b""))
    reader.through(b"1")
    reader.through(b"2")
    reader.through(b"2")
    assert_shared_plan(server, "small", "external", same_description=True, require_rescan=True)
    actual = reader.execute("external")
    assert actual == ([[value]], ["SELECT 1"], b"T", []), actual[1:]
    assert reader.execute("small") == ([["short"]], ["SELECT 1"], b"T", [])
    reader.query("COMMIT")


def check_filtered_parameter_plan(server, reader, writer):
    """Suspend a filtered scan while another Bind changes both parameters."""
    # Background VACUUM publishes a new catalog generation and can legitimately
    # invalidate the plan between Binds. This test needs a stable generation.
    writer.query("CREATE TABLE filtered_rows(k smallint, v smallint) WITH (autovacuum_enabled=false)")
    writer.query("INSERT INTO filtered_rows VALUES " +
                 ",".join(f"({i // 4},{i})" for i in range(2000)))
    writer.query("CREATE INDEX filtered_idx ON filtered_rows(k)")
    writer.query("ANALYZE filtered_rows")
    reader.query("BEGIN")
    reader.socket.sendall(wire.parse(
        "SELECT v FROM filtered_rows WHERE v % 2 = $2 AND $1 = k",
        (20, 23), b"filtered") + wire.frame(b"H", b""))
    reader.through(b"1")

    def bind(name, key, parity):
        reader.socket.sendall(wire.bind((key, parity), statement=b"filtered", portal=name)
                              + wire.frame(b"H", b""))
        reader.through(b"2")

    bind(b"even", b"1", b"0")
    reader.send(b"E", b"even\0" + struct.pack("!I", 1))
    reader.send(b"H")
    first = reader.data_row(reader.through(b"D"))
    reader.through(b"s")
    bind(b"odd", b"2", b"1")
    assert_shared_plan(server, "even", "odd", same_description=True)
    rows, tags, status, errors = reader.execute("odd")
    assert sorted(rows) == [["11"], ["9"]]
    assert (tags, status, errors) == (["SELECT 2"], b"T", [])
    # This bigint shares its low 16 bits with key 1. The probe must
    # be empty while the first portal is suspended.
    bind(b"wrapped", b"65537", b"0")
    assert_shared_plan(server, "even", "wrapped", same_description=True)
    assert reader.execute("wrapped") == ([], ["SELECT 0"], b"T", [])
    rows, tags, status, errors = reader.execute("even")
    assert sorted([first, *rows]) == [["4"], ["6"]]
    assert (tags, status, errors) == (["SELECT 1"], b"T", [])
    reader.socket.sendall(wire.parse(
        "SELECT v FROM filtered_rows WHERE k = $1 AND abs(v) = 7",
        (20,), b"routine") + wire.bind((b"1",), statement=b"routine", portal=b"cold")
        + wire.frame(b"H", b""))
    reader.through(b"2")
    assert_scan_cached(server, "cold", False)
    assert reader.execute("cold") == ([["7"]], ["SELECT 1"], b"T", [])
    reader.query("COMMIT")
    for columns, statement in (("v", b"direct"), ("v, k, v", b"reordered")):
        reader.query("BEGIN")
        check_terminal_rescan(server, reader, columns, statement)
        reader.query("COMMIT")


def check_terminal_rescan(server, reader, columns, statement):
    """Keep a warm projection suspended across other probes of the same smallint index."""
    reader.socket.sendall(wire.parse(f"SELECT {columns} FROM filtered_rows WHERE k = $1", (20,), statement)
                          + wire.frame(b"H", b""))
    reader.through(b"1")

    def bind(name, value):
        reader.socket.sendall(wire.bind((value,), statement=statement, portal=name.encode())
                              + wire.frame(b"H", b""))
        reader.through(b"2")

    def expected(key):
        return sorted([str(v)] if columns == "v" else [str(v), str(key), str(v)]
                      for v in range(4 * key, 4 * key + 4))

    bind("initial", b"3")
    bind("paused", b"1")
    assert_shared_plan(server, "initial", "paused", same_description=True, require_rescan=True)
    reader.send(b"E", b"paused\0" + struct.pack("!I", 1))
    reader.send(b"H")
    first = reader.data_row(reader.through(b"D"))
    reader.through(b"s")
    for name, value in (("overflow", b"65537"), ("missing", None)):
        bind(name, value)
        assert_shared_plan(server, "paused", name, same_description=True)
        assert reader.execute(name) == ([], ["SELECT 0"], b"T", [])
    bind("different", b"2")
    rows, tags, status, errors = reader.execute("different")
    assert sorted(rows) == expected(2)
    assert (tags, status, errors) == (["SELECT 4"], b"T", [])
    rows, tags, status, errors = reader.execute("paused")
    assert sorted([first, *rows]) == expected(1)
    assert (tags, status, errors) == (["SELECT 3"], b"T", [])


def run():
    server = wire.OwnedLisp()
    writer = reader = None
    try:
        server.start()
        writer, reader = Connection(server.port), Connection(server.port)
        [[runtime]] = writer.query("SELECT pg_catalog.pg_lisp_runtime()")
        assert runtime.startswith("SBCL "), runtime
        check_simple_scan(server, reader, writer)
        check_literal_dml(server, reader, writer)
        check_unique_updates(server, reader, writer)
        check_partial_scan_fallback(server, reader, writer)
        check_parameter_plan(server, reader, writer)
        check_toast_parameter_plan(server, reader, writer)
        check_filtered_parameter_plan(server, reader, writer)
        check_dml_bind(reader, writer)
        check_repeatable_read_dml_bind(server, reader, writer)
        check_repeatable_read_select_bind(server, reader, writer)
        check_read_committed_bind_after_truncate(server, reader, writer)
        check_snapshot_read_only_transition(reader, writer)
        check_sorted_volatile_projection(writer)
        check_sorted_file_projection(writer)
        check_ddl_skip_validation(writer)
        check_index_column_limit(writer)
        check_repeated_inline_unique(writer)
        check_equivalent_inline_keys(writer)
        writer.query("CREATE TABLE portal_rows(id int)")
        for isolation, bind_first, explicit, expected in (
                ("READ COMMITTED", True, True, []),
                ("REPEATABLE READ", False, True, []),
                ("READ COMMITTED", True, False, []),
                ("READ COMMITTED", False, True, [["1"]])):
            writer.query("DELETE FROM portal_rows")
            if explicit:
                reader.query(f"BEGIN ISOLATION LEVEL {isolation}")
            reader.prepare("portal_rows", bind=bind_first)
            writer.query("INSERT INTO portal_rows VALUES(1)")
            if not bind_first:
                reader.bind()
            actual = reader.execute()
            assert actual == (expected, [f"SELECT {len(expected)}"],
                              b"T" if explicit else b"I", []), (
                                  isolation, bind_first, explicit, actual)
            reader.query("ROLLBACK")
            # Named prepared statements survive transaction end.
            reader.send(b"C", b"Sstmt\0")
            reader.send(b"S")
            reader.through(b"Z")

        # A bound RC portal must pin a deleted version through VACUUM.
        writer.query("DELETE FROM portal_rows")
        writer.query("INSERT INTO portal_rows VALUES(7)")
        baseline = snapshot_count(server)
        reader.query("BEGIN")
        reader.prepare("portal_rows")
        assert snapshot_count(server) == baseline + 1
        writer.query("DELETE FROM portal_rows")
        writer.query("VACUUM portal_rows")
        assert reader.execute() == ([["7"]], ["SELECT 1"], b"T", [])
        reader.close_portal()
        assert snapshot_count(server) == baseline
        reader.query("ROLLBACK")

        # The saved command ID also excludes this transaction's later writes.
        reader.query("BEGIN")
        reader.bind(statement="stmt", portal="own_write")
        reader.send(b"H")
        reader.through(b"2")
        reader.query("INSERT INTO portal_rows VALUES(8)")
        assert reader.execute("own_write") == ([], ["SELECT 0"], b"T", [])
        reader.query("ROLLBACK")

        # Replacement, errors, commit and disconnect all retire portal pins.
        reader.query("BEGIN")
        reader.prepare("portal_rows", statement="", portal="")
        assert snapshot_count(server) == baseline + 1
        reader.bind(statement="", portal="")
        reader.send(b"H")
        reader.through(b"2")
        assert snapshot_count(server) == baseline + 1
        failed = reader.execute("missing")
        assert failed[3] and failed[3][0]["C"] == "34000", failed
        assert snapshot_count(server) == baseline
        reader.query("ROLLBACK")
        for ending in ("COMMIT", "ROLLBACK"):
            reader.query("BEGIN")
            reader.bind(statement="stmt", portal="")
            reader.send(b"H")
            reader.through(b"2")
            assert snapshot_count(server) == baseline + 1
            reader.query(ending)
            assert snapshot_count(server) == baseline
        reader.bind(statement="stmt", portal="")
        reader.send(b"H")
        reader.through(b"2")
        assert snapshot_count(server) == baseline + 1
        reader.close()
        reader = None
        deadline = time.monotonic() + 5
        while snapshot_count(server) != baseline:
            assert time.monotonic() < deadline, "disconnected portal retained snapshot"
            time.sleep(0.02)

        # Even a constant SELECT portal pins a snapshot without a relation/XID.
        # Its owner must drain that pin rather than coordinate XID wraparound.
        reader = Connection(server.port)
        reader.send(b"P", b"constant\0SELECT 1\0" + struct.pack("!H", 0))
        reader.bind(statement="constant", portal="wrap_pin")
        reader.send(b"H")
        reader.through(b"2")
        server.control(
            "(defparameter pg::*portal-test-owner* nil) "
            "(setf pg::*portal-test-owner* "
            "(loop for backend in (pg::list-backends) "
            "for state = (pg::backend-extended-query-state backend) "
            "when (and state (gethash \"wrap_pin\" (pg::extended-query-state-portals state))) "
            "return backend)) "
            "(assert pg::*portal-test-owner*) "
            "(assert (null (pg::backend-xid pg::*portal-test-owner*))) "
            "(assert (pg::extended-backend-holds-snapshot-p pg::*portal-test-owner*)) "
            "(assert (not (pg::backend-xid-wrap-resource-free-p pg::*portal-test-owner*)))")
        try:
            reader.close_portal("wrap_pin")
            server.control(
                "(assert (not (pg::extended-backend-holds-snapshot-p pg::*portal-test-owner*))) "
                "(assert (pg::backend-xid-wrap-resource-free-p pg::*portal-test-owner*))")
        finally:
            server.control("(makunbound 'pg::*portal-test-owner*)")
        reader.send(b"S")
        reader.through(b"Z")
        assert snapshot_count(server) == baseline
        print("portal-snapshot: PASS (Parse/Bind timing, VACUUM retention and lifecycle cleanup)")
    finally:
        if reader is not None:
            reader.close()
        if writer is not None:
            writer.close()
        server.stop()
        print(f"artifacts: {server.root}")


if __name__ == "__main__":
    run()
