"""Optional application-level C comparisons. See interop/CLIENT-CAPABILITIES.md.

Use the frameworks' public entry points so changes in their generated SQL are
visible here. The permanent wire fixtures need neither framework installed.
"""

import argparse
from contextlib import ExitStack
from pathlib import Path
import runpy
import shutil
import signal

import django
from django.conf import settings
from django.db import DatabaseError, connections, models
import psycopg
import psycopg2
import sqlalchemy as sa
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import Session, registry


def configure(port):
    return {"ENGINE": "django.db.backends.postgresql", "USER": "postgres",
            "HOST": "127.0.0.1", "PORT": port, "NAME": "postgres",
            "OPTIONS": {"connect_timeout": 5, "sslmode": "disable"}}


def seed(port):
    with psycopg.connect(host="127.0.0.1", user="postgres", dbname="postgres",
                         port=port, sslmode="disable") as db:
        for query in (
            "DROP TABLE IF EXISTS app_child",
            "DROP TABLE IF EXISTS app_parent",
            "DROP TABLE IF EXISTS app_new",
            "DROP TABLE IF EXISTS app_default",
            "CREATE TABLE app_parent(id int PRIMARY KEY, label varchar(127) NOT NULL)",
            "CREATE UNIQUE INDEX app_label ON app_parent (lower(label)) WHERE label IS NOT NULL",
            "CREATE TABLE app_child(id int PRIMARY KEY, parent_id integer NOT NULL "
            "REFERENCES app_parent(id) ON DELETE CASCADE)",
            "INSERT INTO app_parent VALUES (1,'Alice')",
            "INSERT INTO app_child VALUES(2,1)",
        ):
            db.execute(query)


class Comparisons:
    def __init__(self):
        self.reference = {}
        self.matches = {}
        self.gaps = []

    def client(self, phase, name):
        def check(action, fn, known_state=None):
            key = name, action
            try:
                result = fn()
            except (sa.exc.DBAPIError, DatabaseError, psycopg.Error, psycopg2.Error) as exc:
                cause = getattr(exc, "orig", None) or exc.__cause__ or exc
                state = getattr(cause, "sqlstate", None) or getattr(cause, "pgcode", None)
                if phase == "p35" and state:
                    return
                if phase != "trial" or known_state is None or state != known_state:
                    raise
                self.gaps.append((name, action, state))
                return
            if phase == "default":
                assert key not in self.reference and result, (key, result)
                self.reference[key] = result
            elif result == self.reference[key]:
                self.matches.setdefault(phase, set()).add(key)
            elif phase == "trial":
                raise AssertionError((key, result, self.reference[key]))
        return check


def sqlalchemy_cases(port, driver, check):
    engine = sa.create_engine(f"postgresql+{driver}://postgres@127.0.0.1:{port}/postgres?sslmode=disable",
                              connect_args={"connect_timeout": 5})
    mapper = registry()
    parent = sa.Table("app_parent", mapper.metadata,
                      sa.Column("id", sa.Integer, primary_key=True, autoincrement=False),
                      sa.Column("label", sa.String(127), nullable=False))

    class Item:
        pass

    mapper.map_imperatively(Item, parent)

    def read():
        with Session(engine) as session:
            item = session.get(Item, 1)
            return item.id, item.label

    def upsert():
        stmt = insert(parent).values(id=3, label="ALICE")
        stmt = stmt.on_conflict_do_update(index_elements=[sa.func.lower(parent.c.label)],
                                          index_where=parent.c.label.is_not(None),
                                          set_={"label": stmt.excluded.label})
        with engine.begin() as conn:
            return tuple(conn.execute(stmt.returning(parent.c.id, parent.c.label)).one())

    def reflect():
        child = sa.Table("app_child", sa.MetaData(), autoload_with=engine)
        return [(t.name, list(t.c.keys())) for t in child.metadata.sorted_tables]

    def create(auto):
        table = sa.Table("app_default" if auto else "app_new", sa.MetaData(),
                         sa.Column("id", sa.Integer, primary_key=True, autoincrement=auto),
                         sa.Column("label", sa.Text))
        with engine.begin() as conn:
            table.create(conn)
            values = {"label": "New"} if auto else {"id": 5, "label": "New"}
            return tuple(conn.execute(table.insert().values(**values)).inserted_primary_key)

    try:
        check("get", read)
        check("expression-upsert", upsert)
        check("get-after", read)
        check("has-table", lambda: sa.inspect(engine).has_table("app_parent"))
        check("tables", lambda: sorted(t for t in sa.inspect(engine).get_table_names() if t.startswith("app_")))
        check("columns", lambda: [(c["name"], str(c["type"]), c["nullable"], c["default"])
                                  for c in sa.inspect(engine).get_columns("app_parent")])
        check("pk", lambda: sa.inspect(engine).get_pk_constraint("app_parent"))
        check("fk", lambda: sa.inspect(engine).get_foreign_keys("app_child"))
        check("indexes", lambda: sa.inspect(engine).get_indexes("app_parent"))
        check("autoload", reflect)
        check("explicit-key", lambda: create(False))
        check("serial", lambda: create(True), "0A000")
    finally:
        mapper.dispose()
        engine.dispose()


def django_cases(alias, check):
    db = connections[alias]

    def model(table, auto=False):
        class Meta:
            db_table = table
            app_label = "app_" + alias

        fields = {"__module__": __name__, "Meta": Meta, "label": models.CharField(max_length=127)}
        if not auto:
            fields["id"] = models.IntegerField(primary_key=True)
        return type(table, (models.Model,), fields)

    item = model("app_parent")
    objects = item.objects.using(alias)

    def read():
        value = objects.get(pk=1)
        return value.pk, value.label

    def upsert():
        rows = objects.bulk_create([item(pk=1, label="ALICE")], update_conflicts=True,
                                   update_fields=["label"], unique_fields=["id"])
        return rows[0].pk, objects.get(pk=1).label

    def create(auto):
        table = model("app_default" if auto else "app_new", auto)
        with db.schema_editor() as editor:
            editor.create_model(table)
        values = {"label": "New"} if auto else {"id": 5, "label": "New"}
        return table.objects.using(alias).create(**values).pk

    def inspect(action, fn):
        def probe():
            with db.cursor() as cur:
                return fn(db.introspection, cur)
        check(action, probe)

    try:
        check("get", read)
        check("bulk-upsert", upsert)
        check("get-after", read)
        inspect("tables", lambda i, c: sorted(t for t in i.table_names(c) if t.startswith("app_")))
        inspect("columns", lambda i, c: [(f.name, f.type_code, f.null_ok)
                                         for f in i.get_table_description(c, "app_parent")])
        inspect("pk", lambda i, c: i.get_primary_key_column(c, "app_parent"))
        inspect("fk", lambda i, c: i.get_constraints(c, "app_child"))
        inspect("indexes", lambda i, c: i.get_constraints(c, "app_parent"))
        inspect("relations", lambda i, c: i.get_relations(c, "app_child"))
        check("explicit-key", lambda: create(False))
        check("identity", lambda: create(True), "42601")
    finally:
        db.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path, required=True)
    parser.add_argument("--p35", type=Path, help="trusted P35 src/lisp tree for a baseline")
    args = parser.parse_args()
    if not __debug__:
        parser.error("assertions are required")
    support = runpy.run_path(str(Path(__file__).with_name("view-performance.py")))
    print("SQLAlchemy", sa.__version__, "Django", django.__version__,
          "Psycopg", psycopg.__version__, "psycopg2", psycopg2.__version__)
    comparisons = Comparisons()
    with ExitStack() as stack:
        ports = {"default": stack.enter_context(support["c_server"](args.postgres_bin.resolve(),
                                                                    autovacuum=False))}
        factories = {"trial": support["OwnedLisp"]}
        if args.p35:
            factories["p35"] = runpy.run_path(str(args.p35.resolve() / "t" / "command-complete.py"))["OwnedLisp"]
        for phase, factory in factories.items():
            server = factory(parameters=(("autovacuum", "off"),))
            stack.callback(shutil.rmtree, server.root)
            stack.callback(server.stop)
            server.start()
            ports[phase] = server.port
        settings.configure(DATABASES={key: configure(p) for key, p in ports.items()},
                           INSTALLED_APPS=[], USE_TZ=True, TIME_ZONE="UTC",
                           DEFAULT_AUTO_FIELD="django.db.models.BigAutoField")
        django.setup()
        for phase, port in ports.items():
            for driver in ("psycopg", "psycopg2"):
                seed(port)
                sqlalchemy_cases(port, driver, comparisons.client(phase, "sqlalchemy-" + driver))
            seed(port)
            django_cases(phase, comparisons.client(phase, "django"))
    total = len(comparisons.reference)
    for name in ("sqlalchemy-psycopg", "sqlalchemy-psycopg2", "django"):
        assert comparisons.reference[name, "get-after"] == (1, "ALICE")
    for name in ("sqlalchemy-psycopg", "sqlalchemy-psycopg2"):
        assert comparisons.reference[name, "pk"]["constrained_columns"] == ["id"]
        assert comparisons.reference[name, "fk"][0]["options"]["ondelete"] == "CASCADE"
        index, = comparisons.reference[name, "indexes"]
        assert index["unique"] and index["expressions"] and index["dialect_options"]["postgresql_where"]
        assert [table for table, _ in comparisons.reference[name, "autoload"]] == ["app_parent", "app_child"]
    assert comparisons.reference["django", "relations"] == {"parent_id": ("id", "app_parent")}
    for phase in factories:
        print(f"{phase} matched {len(comparisons.matches.get(phase, set()))}/{total} C results")
    for gap in comparisons.gaps:
        print("known DDL gap", *gap)
    assert total == len(comparisons.matches["trial"]) + len(comparisons.gaps)


def terminate(signum, frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, terminate)
    main()
