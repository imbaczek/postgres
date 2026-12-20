"""Audit page ownership during existing SQL scans, outside the timed suite."""

import json
import runpy
from pathlib import Path


HERE = Path(__file__).resolve().parent
FIXTURE = runpy.run_path(str(HERE / "hash-join-fixed-width.py"))
HOLDOUT = runpy.run_path(str(HERE / "hash-join-holdout.py"))


def observe(server, run, force_copies):
    server.control("(scan-probe-start " + ("t" if force_copies else "nil") + ")")
    try:
        run(1)
    finally:
        reply = server.control("(scan-probe-finish)")
    line = next((s for s in reply.splitlines() if s.startswith("PAGES ")), None)
    assert line, reply
    fields = (item.split("=") for item in line.split()[1:])
    counts = {key.lower(): int(value) for key, value in fields}
    acquired = counts["acquired"]
    assert acquired > 0 and counts["retained"] == 0, counts
    assert counts["direct_reads"] == counts["spill"] == counts["reads"] == 0, counts
    assert counts["registered"] == counts["borrowed"], counts
    assert counts["copied" if force_copies else "borrowed"] == acquired, counts
    assert counts["borrowed" if force_copies else "copied"] == 0, counts
    return counts


def check(case):
    with FIXTURE["lisp_connection"]() as (server, connection):
        sql, result, _ = HOLDOUT["prepare"](connection, case)
        connection.query("SET work_mem = '64kB'")
        run = HOLDOUT["checked_runner"](connection, case, sql, result)
        plan = connection.query("EXPLAIN " + sql)
        server.control(Path(__file__).with_suffix(".lisp").read_text() + "\n(scan-probe-install)")
        for stage in ("checkpointed", "updated"):
            if stage == "checkpointed":
                connection.query("CHECKPOINT")
            else:
                # Keep the query result unchanged and the updated page dirty.
                connection.query("BEGIN")
                table = "hold_l" if case == "wide_left" else "hold_scan"
                connection.query(f"UPDATE {table} SET k = k WHERE k = 1")
            run(1)
            observed = []
            for forced in (False, True):
                counts = observe(server, run, forced)
                record = dict(case=case, stage=stage, forced=forced, plan=plan, **counts)
                print(json.dumps(record), flush=True)
                # The TOAST index also decodes metapages under the cache lock.
                assert counts["clean"] + counts["meta"] == counts["hits"], counts
                if stage == "checkpointed":
                    assert counts["clean"] == counts["acquired"], counts
                else:
                    assert counts["clean"] < counts["acquired"], counts
                observed.append((counts["acquired"], counts["clean"], counts["meta"]))
            assert observed[0] == observed[1], observed
        connection.query("ROLLBACK")


if __name__ == "__main__":
    for name in ("int4_scan", "mixed_scan", "wide_left"):
        check(name)
