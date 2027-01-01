"""Removing a foreign key must retire enforcement on both relations."""

from functools import partial

from subqueries import paired_statement


DROP = "ALTER TABLE drop_child DROP CONSTRAINT "
NAMES = ("SELECT conname,convalidated FROM pg_constraint "
         "WHERE conrelid='drop_child'::regclass AND contype='f' ORDER BY conname")
TRIGGERS = ("SELECT count(*) FROM pg_trigger WHERE tgrelid IN "
            "('drop_child'::regclass, 'drop_parent'::regclass)")


def check_replacement(run):
    run("CREATE TABLE fk_target (id int PRIMARY KEY)")
    run("CREATE TABLE fk_change (a int CONSTRAINT link REFERENCES fk_target,b int)")
    run("INSERT INTO fk_target VALUES (1)")
    run("INSERT INTO fk_change VALUES (1,2)")
    alter = "ALTER TABLE fk_change "
    replace = alter + "DROP CONSTRAINT link, ADD CONSTRAINT link FOREIGN KEY (b) REFERENCES fk_target"
    keys = ("SELECT conname,convalidated FROM pg_constraint WHERE "
            "conrelid='fk_change'::regclass ORDER BY conname")
    run(replace, "23503")
    assert run(keys) == [["link", "t"]]
    run("INSERT INTO fk_change VALUES (3,1)", "23503")
    run("BEGIN")
    run("SAVEPOINT old_key")
    run(replace + " NOT VALID")
    assert run(keys) == [["link", "f"]]
    run("INSERT INTO fk_change VALUES (3,1)")
    run("ROLLBACK TO old_key")
    run("INSERT INTO fk_change VALUES (3,1)", "23503")
    run("ROLLBACK")

    run(alter + "ADD COLUMN note int, DROP CONSTRAINT link, "
        "ADD CONSTRAINT fk_note FOREIGN KEY (note) REFERENCES fk_target")
    run("INSERT INTO fk_change VALUES (3,1,3)", "23503")
    run(alter + "ADD CONSTRAINT fk_a FOREIGN KEY (a) REFERENCES fk_target, "
        "ADD CONSTRAINT fk_b FOREIGN KEY (b) REFERENCES fk_target NOT VALID")
    assert run(keys) == [["fk_a", "t"], ["fk_b", "f"], ["fk_note", "t"]]
    run(alter + "DROP CONSTRAINT fk_a, DROP CONSTRAINT fk_b")
    assert run(keys) == [["fk_note", "t"]]
    run(alter + "DROP CONSTRAINT fk_note, DROP COLUMN note")
    assert run(keys) == []
    run("DROP TABLE fk_target")
    run("DROP TABLE fk_change")


def check(peers):
    run = partial(paired_statement, peers)
    check_replacement(run)
    run("CREATE TABLE drop_parent (id int PRIMARY KEY)")
    run("CREATE TABLE drop_child (id int PRIMARY KEY, ref int CONSTRAINT ref_parent "
        "REFERENCES drop_parent DEFERRABLE INITIALLY DEFERRED)")
    run("INSERT INTO drop_parent VALUES (1)")
    run("INSERT INTO drop_child VALUES (1,1)")
    assert run(TRIGGERS) == [["4"]]
    for sql in ("DELETE FROM drop_parent", "INSERT INTO drop_child VALUES (2,2)"):
        run("BEGIN")
        run(sql)
        run(DROP + "ref_parent", "55006")
        run("ROLLBACK")

    run("BEGIN")
    run("ALTER TABLE drop_child RENAME CONSTRAINT ref_parent TO \"Renamed FK\"")
    run("SAVEPOINT old_link")
    run(DROP + 'IF EXISTS "Renamed FK"')
    assert run(NAMES) == []
    assert run(TRIGGERS) == [["0"]]
    run("DELETE FROM drop_parent")
    run("INSERT INTO drop_child VALUES (2,2)")
    run("ROLLBACK TO old_link")
    assert run(NAMES) == [["Renamed FK", "t"]]
    assert run(TRIGGERS) == [["4"]]
    run("SET CONSTRAINTS ALL IMMEDIATE")
    run("INSERT INTO drop_child VALUES (2,2)", "23503")
    run("ROLLBACK")
    assert run(NAMES) == [["ref_parent", "t"]]
    run("DELETE FROM drop_parent", "23503")

    run("BEGIN")
    run(DROP + "ref_parent RESTRICT")
    run(DROP + "IF EXISTS ref_parent")
    run("INSERT INTO drop_child VALUES (2,2)")
    run("ALTER TABLE drop_child ADD CONSTRAINT ref_parent FOREIGN KEY(ref) "
        "REFERENCES drop_parent(id) NOT VALID")
    run("COMMIT")
    assert run(NAMES) == [["ref_parent", "f"]]
    run("INSERT INTO drop_child VALUES (3,3)", "23503")
    run("ALTER TABLE drop_child RENAME CONSTRAINT ref_parent TO ref_added")
    run(DROP + "ref_parent", "42704")
    run(DROP + "IF EXISTS ref_added")
    assert run(NAMES) == []
    assert run(TRIGGERS) == [["0"]]
    run("DELETE FROM drop_parent")
    run("INSERT INTO drop_child VALUES (3,3)")
    run("DROP TABLE drop_parent")

    # Keep a sibling foreign key to the same parent while removing a cascade.
    run("CREATE TABLE drop_shared (id int PRIMARY KEY)")
    run("CREATE TABLE drop_many (a int REFERENCES drop_shared ON DELETE CASCADE, "
        "b int REFERENCES drop_shared)")
    run("INSERT INTO drop_shared VALUES (1),(2)")
    run("INSERT INTO drop_many VALUES (1,2)")
    run("ALTER TABLE drop_many DROP CONSTRAINT drop_many_a_fkey")
    run("DELETE FROM drop_shared WHERE id=1")
    assert run("SELECT * FROM drop_many") == [["1", "2"]]
    run("DELETE FROM drop_shared WHERE id=2", "23503")
    run("CREATE TABLE drop_self (id int PRIMARY KEY, ref int REFERENCES drop_self)")
    run("ALTER TABLE drop_self DROP CONSTRAINT drop_self_ref_fkey")
    run("INSERT INTO drop_self VALUES (1,2)")
    print("dml: foreign key drops, pending events, savepoints and replacement PASS", flush=True)


def check_restart(peers):
    run = partial(paired_statement, peers)
    assert run(NAMES) == []
    assert run("SELECT * FROM drop_child ORDER BY id") == [["1", "1"], ["2", "2"], ["3", "3"]]
    run("INSERT INTO drop_child VALUES (4,4)")
    run("INSERT INTO drop_self VALUES (2,3)")
    run("DELETE FROM drop_shared WHERE id=2", "23503")
    run("INSERT INTO drop_many VALUES (9,2)")
