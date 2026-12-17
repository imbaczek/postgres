"""Contract checks for fixed performance scoring."""
import json
from pathlib import Path
import runpy
import tempfile
import unittest

from performance_report import read_batches, summarize, validate_diagnostic

SUITE = runpy.run_path(str(Path(__file__).with_name("performance-suite.py")))["manifest"]()


class Qualification(unittest.TestCase):
    def test_denominators(self):
        jobs = SUITE["jobs"]
        self.assertEqual(len(jobs), 161)
        self.assertEqual(sum(not job["labels"] for job in jobs.values()), 29)
        self.assertEqual(sum(len(job["labels"]) * job["batches"] for job in jobs.values()), 1285)
        phases = {(name.rsplit(".", 1)[0], label) for name, job in jobs.items() for label in job["labels"]}
        self.assertEqual(len(phases), 167)

    def test_pair_identity(self):
        job = SUITE["jobs"]["P10.width.oid.0"]
        rows = [dict(engine=engine, case="oid", phase=phase, sample=1, cpu_ns=100, wall_ns=200,
                     ready_rss_kib=100, peak_after_kib=110, peak_growth_kib=10)
                for engine in ("c", "lisp") for phase in ("plain", "insert", "cascade")]
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "rows.jsonl"

            def parse(records):
                path.write_text("".join(json.dumps(row) + "\n" for row in records))
                return read_batches(path, job)

            self.assertEqual(set(parse(rows)), set(job["labels"]))
            for invalid in (rows[:-1], rows + rows[:1], rows + [{"unsupported": "oid"}],
                            rows[:-1] + [dict(rows[-1], wall_ns=float("inf"))],
                            rows[:-1] + [dict(rows[-1], sample=2)]):
                with self.assertRaises(ValueError):
                    parse(invalid)

    def test_diagnostic_pairing(self):
        job = SUITE["jobs"]["P06.reference"]
        rows = [dict(engine=engine, predicate=str(i)) for engine in ("c", "lisp") for i in range(59)]
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "plans.jsonl"
            path.write_text("".join(json.dumps(row) + "\n" for row in rows))
            validate_diagnostic(path, "P06.reference", job)
            for predicate in ("0", "extra"):
                rows[-1]["predicate"] = predicate
                path.write_text("".join(json.dumps(row) + "\n" for row in rows))
                with self.assertRaises(ValueError):
                    validate_diagnostic(path, "P06.reference", job)

    def test_all_pairs_and_zero_growth(self):
        baseline = dict(cpu_ms=1, growth_kib=0, peak_kib=100, ready_kib=100, wall_ms=2)
        slow = dict(baseline, cpu_ms=3.1, growth_kib=1, peak_kib=101)
        pairs = [(baseline, baseline)] * 2 + [(baseline, slow)]
        result = summarize(pairs, 3)
        self.assertEqual(result["cpu"]["pairs3"], 2)
        self.assertFalse(result["cpu"]["pass3"])
        self.assertIsNone(result["rss"]["median"])
        self.assertEqual(result["rss"]["pairs3"], 2)
        self.assertFalse(summarize(pairs[:2], 3)["cpu"]["pass3"])


if __name__ == "__main__":
    unittest.main()
