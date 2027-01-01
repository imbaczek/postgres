"""Shared heap, B-tree and out-of-line data for the two PITR fork drills."""

import random
import string

from index_recovery import check_serial_leaf


def witness(generation):
    """Keep the text out of line even when C compresses TOAST values."""
    source = random.Random(generation)
    return "".join(source.choices(string.ascii_letters + string.digits, k=13519))


def populate_branch(db, generation):
    """Make the new heap and index larger than the truncated originals."""
    if generation == 1:
        db.query("CREATE TABLE branch (id integer PRIMARY KEY)")
        db.query("CREATE TABLE regrown (id integer PRIMARY KEY, label text) WITH (autovacuum_enabled=false)")
    else:
        db.query("TRUNCATE regrown")
    db.query(f"INSERT INTO branch VALUES({generation})")
    db.query(f"INSERT INTO regrown VALUES ({-generation},'{witness(generation)}')")
    label = str(generation) * 112
    db.query(f"INSERT INTO regrown SELECT i,'{label}' FROM generate_series(1,{1024*generation}) AS s(i)")
    db.query("VACUUM FREEZE ANALYZE regrown")
    check_branch(db, generation)


def check_branch(db, generation, server=None):
    """Use the same oracle for the ancestor, pre-truncate and fresh backups."""
    assert db.query("SELECT count(*) FROM branch") == [[str(generation)]]
    label = str(generation) * 112
    expected = [[str(-generation), witness(generation)]]
    expected.extend([str(i), label] for i in range(1, 1024*generation+1))
    assert db.query("SELECT id,label FROM regrown ORDER BY id") == expected
    assert db.query("SELECT id,label FROM regrown WHERE id<0") == expected[:1]
    if server is not None:
        # Standby SQL may use a heap scan. Inspect actual leaf TIDs too.
        check_serial_leaf(server, db, "regrown_pkey", [-generation, 1, 2], generation - 3)
