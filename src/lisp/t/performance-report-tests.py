"""Contract checks for fixed performance scoring."""
import contextlib
import io
import json
from pathlib import Path
import runpy
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from performance_report import read_batches, summarize, validate_diagnostic

SUITE = runpy.run_path(str(Path(__file__).with_name("performance-suite.py")))["manifest"]()


class Qualification(unittest.TestCase):
    def test_paired_startup_failure_keeps_log_tail(self):
        workload = runpy.run_path(str(Path(__file__).with_name("workload-reference.py")))
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "fixture"
            path.mkdir()
            (path / "server.log").write_bytes(b"old" + b"x" * 8192 + b"\xffstartup failed")

            def start():
                raise RuntimeError("exited")

            server = SimpleNamespace(root=path, start=start, stop=lambda: None)
            with patch.dict(workload["memory"], OwnedLisp=lambda: server), \
                    patch.dict(workload["view"], c_server=contextlib.nullcontext), \
                    contextlib.redirect_stderr(io.StringIO()) as errors, \
                    contextlib.redirect_stdout(io.StringIO()) as output:
                with self.assertRaisesRegex(RuntimeError, "exited"):
                    with workload["paired_servers"](None, 1):
                        self.fail("unexpected startup")
            self.assertFalse(path.exists())
            self.assertEqual(output.getvalue(), "")
            self.assertNotIn("old", errors.getvalue())
            self.assertIn("startup failed", errors.getvalue())

    def test_vacuum_deletion_cost(self):
        vacuum = runpy.run_path(str(Path(__file__).with_name("vacuum-reference.py")))
        config = vacuum["workload"]("single", 5000, True)
        counters = dict.fromkeys(("syscr", "syscw", "rchar", "wchar", "read_bytes", "write_bytes"), 0)
        rows = [dict(engine=engine, case="int4_index", phase=phase, sample=i,
                     workload=config, cpu_ns=100, wall_ns=200, ready_rss_kib=100, peak_before_kib=110,
                     peak_after_kib=112, peak_growth_kib=12, allocated_bytes=50, gc_cpu_ns=0,
                     wal_insert_bytes=i * size, process_io=counters)
                for phase, size in (("delete", 10), ("deleted", 20))
                for i in range(1, 13) for engine in ("c", "lisp")]
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "samples.jsonl"

            def report(records, deletion_cost=True):
                path.write_text("".join(json.dumps(row) + "\n" for row in records))
                return vacuum["report"](path, "single", deletion_cost=deletion_cost)

            result = report(rows)
            self.assertEqual(result["int4_index.delete"]["lisp"]["wal_insert_bytes"], 65)
            self.assertEqual(result["int4_index.deleted"]["c"]["wal_insert_bytes"], 130)
            with self.assertRaises(ValueError):
                report(rows, False)
            with self.assertRaises(ValueError):
                report(rows[1:])
            for change in (dict(wal_insert_bytes=0), dict(workload=vacuum["workload"]("single", 5000))):
                with self.assertRaises(ValueError):
                    report([dict(rows[0], **change), *rows[1:]])

    def test_point_setup_keys(self):
        setup = runpy.run_path(str(Path(__file__).with_name("point-setup-reference.py")))
        cases = dict(setup["cases"]())
        self.assertEqual(len(cases), 9)
        for name, config in cases.items():
            options = SimpleNamespace(**dict(config, rows=32))
            keys = setup["setup_keys"](options)
            generated = [setup["point"]["key_for"](i, options) for i in range(options.rows)]
            if name.startswith("P08.ordered."):
                order = int if options.key_type in ("int4", "int8") else str
                self.assertEqual(keys, sorted(generated, key=order))
            else:
                self.assertEqual(options.seed, 4404)
                self.assertCountEqual(keys, generated)
                self.assertNotEqual(keys, generated)
                self.assertEqual(keys, setup["setup_keys"](options))

    def test_point_setup_report(self):
        setup = runpy.run_path(str(Path(__file__).with_name("point-setup-reference.py")))
        rows = [dict(case=name, phase="setup", sample=i, workload=config, engine=engine,
                     cpu_ns=100, wall_ns=200, ready_rss_kib=100, peak_before_kib=110,
                     peak_after_kib=112, peak_growth_kib=12, allocated_bytes=50, gc_cpu_ns=0,
                     wal_insert_bytes=100 * i, process_io={"wchar": 200 * i},
                     plan="Index Scan using idempotency_keys_pkey on idempotency_keys")
                for name, config in setup["cases"]() for i in range(1, 4) for engine in ("c", "lisp")]
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "samples.jsonl"

            def report(records):
                path.write_text("".join(json.dumps(row) + "\n" for row in records))
                return setup["report"](path)

            summary = report(rows)["P08.shuffled.int4.setup"]
            self.assertEqual(summary["lisp"]["wal_insert_bytes"], 200)
            self.assertEqual(summary["c"]["wchar"], 400)
            for change in (dict(wal_insert_bytes=0), dict(process_io={"wchar": -1}),
                           dict(plan="Seq Scan on idempotency_keys"),
                           dict(workload=dict(rows[0]["workload"], seed=123))):
                with self.assertRaises(ValueError):
                    report([dict(rows[0], **change), *rows[1:]])

    def test_join_diagnostics(self):
        joins = runpy.run_path(str(Path(__file__).with_name("join-reference.py")))
        configs = joins["configurations"]()
        self.assertEqual(len(configs), 13)
        rows = []
        for name, config in configs.items():
            case, job, phase = name.split(".", 2)
            outer = {"Node Type": "Seq Scan", "Relation Name": "hash_build",
                     "Actual Rows": config["build_rows"]}
            inner = {"Node Type": "Seq Scan"}
            if config["algorithm"] == "parameterized":
                inner = {"Node Type": "Index Scan", "Index Name": "hash_probe_key",
                         "Index Cond": "(k = b.k)", "Actual Rows": 1, "Actual Loops": 256}
            target = "Hash Join" if config["algorithm"] == "hash" else "Nested Loop"
            node = {"Node Type": target, "Actual Rows": config["matches"],
                    "Actual Loops": 1, "Plans": [outer, inner]}
            rows.extend(dict(engine=engine, case=case + "." + job, phase=phase, sample=sample,
                             workload=config, plan=json.dumps([{"Plan": node}]), cpu_ns=100,
                             wall_ns=200, ready_rss_kib=100, peak_before_kib=110,
                             peak_after_kib=112, peak_growth_kib=12, allocated_bytes=100, gc_cpu_ns=0)
                        for sample in range(1, 4) for engine in ("c", "lisp"))
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "samples.jsonl"

            def report(records):
                path.write_text("".join(json.dumps(row) + "\n" for row in records))
                return joins["report"](path)

            self.assertEqual(report(rows).keys(), configs.keys())
            with self.assertRaisesRegex(ValueError, "missing"):
                report(rows[:-1])
            row = next(r for r in rows if r["phase"] == "parameterized.4MB")
            plan = json.loads(row["plan"])
            plan[0]["Plan"]["Plans"][1]["Actual Loops"] = 1
            row["plan"] = json.dumps(plan)
            with self.assertRaisesRegex(ValueError, "parameterized"):
                report(rows)
            plan[0]["Plan"]["Actual Rows"] = 0
            row["plan"] = json.dumps(plan)
            with self.assertRaisesRegex(ValueError, "match count"):
                report(rows)

    def test_planner_diagnostics(self):
        planner = runpy.run_path(str(Path(__file__).with_name("planner-reference.py")))
        plans = {
            "range-planning.explain": [
                {"Node Type": "Bitmap Heap Scan", "Actual Rows": 21,
                 "Plans": [{"Node Type": "Bitmap Index Scan", "Index Name": "measured_range_idx"}]},
                {"Node Type": "Seq Scan", "Actual Rows": 3466}],
            "join-planning.explain": [{"Node Type": "Hash Join", "Plan Rows": 996624, "Actual Rows": 979200}],
            "execution.narrow_range": ["Aggregate", "Index Scan"],
            "execution.range_residual": ["Aggregate", "Bitmap Heap Scan", "Bitmap Index Scan"],
            "execution.numeric_join": ["Aggregate", "Hash Join", "Seq Scan", "Seq Scan"],
        }
        rows = [dict(engine=engine, case=name.split(".")[0], phase=name.split(".")[1],
                     sample=sample, workload=config, plan=json.dumps(plans.get(name, ["Filter", 28680])),
                     cpu_ns=100, wall_ns=200, ready_rss_kib=100, peak_before_kib=110,
                     peak_after_kib=112, peak_growth_kib=12, allocated_bytes=100, gc_cpu_ns=0)
                for name, config in planner["configuration"]().items()
                for sample in range(1, 4) for engine in ("c", "lisp")]
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "samples.jsonl"

            def report(records, sample_control=False):
                path.write_text("".join(json.dumps(row) + "\n" for row in records))
                return planner["report"](path, sample_control)

            self.assertEqual(len(report(rows)), 8)
            control = [dict(row, workload=dict(row["workload"], c_statistics_target=1))
                       for row in rows if row["case"] == "analyze"]
            self.assertEqual(len(report(control, True)), 3)
            with self.assertRaisesRegex(ValueError, "configuration"):
                report([row for row in rows if row["case"] == "analyze"], True)
            with self.assertRaisesRegex(ValueError, "missing"):
                report(rows[:-1])
            with self.assertRaisesRegex(ValueError, "configuration"):
                report([dict(rows[0], workload=dict(rows[0]["workload"], repeats=1)), *rows[1:]])
            for name, plan, error in [
                ("analyze.float", ["Filter", 100], "skew"),
                ("execution.range_residual", ["Aggregate", "Seq Scan"], "Index"),
                ("join-planning.explain", [{"Node Type": "Hash Join", "Actual Rows": 6800}], "actual rows"),
                ("range-planning.explain", [{"Actual Rows": 21}, {"Actual Rows": 3466}], "range plans"),
            ]:
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, error):
                    report([dict(row, plan=json.dumps(plan)) if row["case"] + "." + row["phase"] == name
                            else row for row in rows])

    def test_range_counters(self):
        ranges = runpy.run_path(str(Path(__file__).with_name("range-reference.py")))
        sampler = ranges["reference"]["support"]["allocation_and_gc_cpu"]
        with patch("socket.socket") as socket:
            client = socket.return_value.__enter__.return_value
            counters = ranges["RangeCounters"]("pg.sock")
            client.recv.side_effect = [b"pg> \nALLOC-G", b"C=123:45\npg> \nb", b"ye\n", b""]
            self.assertEqual(sampler(counters), (123, 45))
            client.connect.assert_called_once_with("pg.sock")
            self.assertTrue(client.sendall.call_args.args[0].endswith(b"\n(quit)\n"))
            for tail in (b"", b"bye", b";; read error: bad form\nbye\n", b";; error: bad data\nbye\n"):
                client.recv.side_effect = [b"ALLOC-GC=123:45\n", tail, b""]
                with self.assertRaisesRegex(ValueError, "control request"):
                    sampler(counters)

    def test_control_deadline_includes_all_fragments(self):
        ranges = runpy.run_path(str(Path(__file__).with_name("range-reference.py")))
        control = ranges["RangeCounters"](("127.0.0.1", 55432))
        with patch("socket.socket") as socket, patch("time.monotonic", side_effect=[1, 2, 4, 10]):
            client = socket.return_value.__enter__.return_value
            client.recv.side_effect = [b"pg> partial", b" reply\nbye\n", b""]
            with self.assertRaises(TimeoutError) as raised:
                control.control("(checkpoint)", deadline=10)
        if hasattr(BaseException, "add_note"):
            self.assertIn("partial", " ".join(raised.exception.__notes__))
        client.sendall.assert_called_once_with(b"(checkpoint)\n(quit)\n")
        self.assertEqual([call.args[0] for call in client.settimeout.call_args_list], [9, 8, 6])
        client.recv.assert_called_once()

    def test_control_without_timeout(self):
        ranges = runpy.run_path(str(Path(__file__).with_name("range-reference.py")))
        control = ranges["RangeCounters"]("pg.sock", timeout=0)
        with patch("socket.socket") as socket:
            client = socket.return_value.__enter__.return_value
            client.recv.side_effect = [b"pg> ok\nbye\n", b""]
            self.assertEqual(control.control("(checkpoint)"), "pg> ok\nbye\n")
        self.assertEqual([call.args[0] for call in client.settimeout.call_args_list], [None] * 4)

    def test_reload_probes_share_one_deadline(self):
        module = runpy.run_path(str(Path(__file__).with_name("interop") / "control_client.py"))
        calls = []

        def control(expression, *, deadline):
            calls.append((expression, deadline))
            return ":WAITING" if len(calls) == 1 else ":DONE"

        with patch("time.monotonic", side_effect=[10, 20]), patch("time.sleep"):
            module["wait_for_reload"](control, "(ready-p)")
        self.assertEqual(calls, [("(if (ready-p) :done :waiting)", 70)] * 2)

    def test_lost_control_preserves_range_failure(self):
        driver = runpy.run_path(str(Path(__file__).with_name("concurrency-ownership.py")))
        run = driver["run"]
        error = ValueError("DDL failed")
        reader = SimpleNamespace(backend_pid=77)
        future = SimpleNamespace(done=lambda: False)

        def fail(connections, counters):
            with driver["range_probe"](counters, reader, 4), driver["paused_reader"](counters, future):
                raise error

        with patch.dict(run.__globals__, range_races=fail), patch("socket.socket") as socket, \
                patch("time.monotonic", return_value=7):
            client = socket.return_value.__enter__.return_value
            client.recv.side_effect = [b":ARMED\nbye\n", b"", b":PAUSED\nbye\n", b""] + [
                TimeoutError("control unavailable") for _ in range(4)]
            with self.assertRaises(ValueError) as raised:
                run([], "pg.sock", ["range"])
        self.assertIs(raised.exception, error)
        requests = [call.args[0].splitlines()[0] for call in client.sendall.call_args_list]
        self.assertEqual(requests[2:5], [b"(range-test-release)", b"(range-test-owners)", b"(range-test-finish)"])
        self.assertEqual(len(requests), 6 if hasattr(error, "add_note") else 5)
        self.assertEqual(client.settimeout.call_args.args[0], 1)
        if hasattr(error, "add_note"):
            self.assertEqual(len(error.__notes__), 4)
            self.assertIn("control unavailable", error.__notes__[-1])

    def test_successful_query_requires_verified_cleanup(self):
        driver = runpy.run_path(str(Path(__file__).with_name("btree-range-memory.py")))
        replies = iter([":ARMED", "RANGE=1 4 3 0 0"])
        counters = SimpleNamespace(control=lambda expression: next(replies))
        with self.assertRaisesRegex(AssertionError, "RANGE=1"):
            with driver["range_probe"](counters, SimpleNamespace(backend_pid=42)):
                pass

    def test_range_diagnostics(self):
        ranges = runpy.run_path(str(Path(__file__).with_name("range-reference.py")))
        plans = {"sequential": "Top-N Sort\n  Seq Scan on range_workload",
                 "equality": "Sort\n  Index Scan using range_workload_ix on range_workload",
                 "bounded": "Limit\n  Index Scan using range_workload_ix on range_workload"}
        rows = [dict(engine=engine, case="P03.range." + variant, phase=phase, sample=sample,
                     workload=config, plan=plan, cpu_ns=100, wall_ns=200, ready_rss_kib=100,
                     peak_before_kib=110, peak_after_kib=112, peak_growth_kib=12,
                     allocated_bytes=100, gc_cpu_ns=0)
                for variant, plan in plans.items() for phase, config in ranges["cases"](variant)
                for sample in range(1, 4) for engine in ("c", "lisp")]
        self.assertEqual(len(rows), 270)
        bounded = ("Limit\n  Index Only Scan Backward using range_workload_ix on range_workload\n"
                   "    Index Cond: ((tenant = 0) AND (id >= 10) AND (id < 20))")
        for row in rows:
            if row["engine"] == "c" and row["workload"]["variant"] == "bounded":
                row["plan"] = bounded
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "samples.jsonl"

            def report(records):
                path.write_text("".join(json.dumps(row) + "\n" for row in records))
                return ranges["report"](path)

            result = report(rows)
            self.assertEqual(len(result), 45)
            self.assertEqual(result["P03.range.bounded.bp5000_limit10000"]["cpu"]["pairs3"], 3)
            self.assertEqual(result["P03.range.bounded.bp5000_limit10000"]["lisp"]["counters"],
                             "unix-socket")
            # A subprocess before even one probe changes the timing population.
            with self.assertRaisesRegex(ValueError, "configuration"):
                report([*rows[:-1], dict(rows[-1], workload=dict(rows[-1]["workload"],
                                                                lisp_counters="subprocess"))])
            with self.assertRaisesRegex(ValueError, "missing"):
                report(rows[:-1])
            with self.assertRaisesRegex(ValueError, "configuration"):
                report([*rows[:-1], dict(rows[-1], workload=dict(rows[-1]["workload"], rows=10000))])
            with self.assertRaisesRegex(ValueError, "unexpected bounded plan"):
                report([*rows[:-1], dict(rows[-1], plan=plans["equality"])])
            with self.assertRaisesRegex(ValueError, "unexpected bounded plan"):
                report([*rows[:-2], dict(rows[-2], plan=bounded.replace("Index Cond:", "Filter:")), rows[-1]])

    def test_index_diagnostics(self):
        index = runpy.run_path(str(Path(__file__).with_name("index-reference.py")))
        sequential = "Seq Scan on index_workload"
        indexed = "Index Scan using workload_index on index_workload"
        bitmap = "Bitmap Heap Scan on index_workload\n  ->  Bitmap Index Scan on workload_index"

        def lookup_plan(options, engine):
            if options["variant"] == "sequential":
                return sequential
            return bitmap if engine == "c" and options["variant"] == "full" else indexed

        rows = [dict(engine=engine, case=name, phase=phase, sample=sample, workload=options,
                     cpu_ns=100 if engine == "c" else sample * 150, wall_ns=500,
                     ready_rss_kib=100, peak_before_kib=110, peak_after_kib=112,
                     peak_growth_kib=12, allocated_bytes=100, gc_cpu_ns=0,
                     plan=lookup_plan(options, engine) if phase == "lookup" else None)
                for name, phases, options in index["cases"]() for phase in phases
                for sample in range(1, 4) for engine in ("c", "lisp")]
        self.assertEqual(len(rows), 228)
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "samples.jsonl"

            def report(position=0, **changes):
                records = rows.copy()
                records[position] = dict(rows[position], **changes)
                path.write_text("".join(json.dumps(row) + "\n" for row in records))
                return index["report"](path)

            result = report()
            self.assertEqual(len(result), 38)
            self.assertEqual(result["P04.expression.partial.90.lookup"]["cpu"]["pairs3"], 2)
            self.assertEqual(result["P04.external.concurrent.build"]["rss"]["pairs2"], 3)
            self.assertEqual(result["P04.concurrent.distinct_unique.drop"]["cpu"]["worst"], 4.5)
            with self.assertRaisesRegex(ValueError, "missing plan"):
                report(plan=" ")
            with self.assertRaisesRegex(ValueError, "sequential.1.lookup c sample 1"):
                report(plan=indexed)
            for variant, engine, wrong in (("partial", "lisp", sequential),
                                           ("full", "lisp", bitmap),
                                           ("full", "c", bitmap.replace("index_workload", "other_table")),
                                           ("full", "c", bitmap + "_other")):
                position = next(i for i, row in enumerate(rows)
                                if row["case"] == f"P04.expression.{variant}.90"
                                and row["phase"] == "lookup" and row["sample"] == 3
                                and row["engine"] == engine)
                with self.assertRaisesRegex(ValueError, f"{variant}.90.lookup {engine} sample 3"):
                    report(position, plan=wrong)
            with self.assertRaisesRegex(ValueError, "configuration"):
                report(workload=dict(rows[0]["workload"], percentage=10))

    def test_mixed_wal(self):
        mixed = runpy.run_path(str(Path(__file__).with_name("mixed-reference.py")))
        rows = [dict(engine=engine, case=mixed["NAME"], phase=mode, sample=sample,
                     workload=mixed["configuration"](mode), cpu_ns=100, wall_ns=200,
                     ready_rss_kib=100, peak_before_kib=110, peak_after_kib=112,
                     peak_growth_kib=12, allocated_bytes=100, gc_cpu_ns=0,
                     wal_insert_bytes=weight * size * scale)
                for weight, mode in enumerate(mixed["MODES"], 1)
                for sample, size in enumerate((30, 10, 80), 1)
                for engine, scale in (("c", 1), ("lisp", 100))]
        points = mixed["RECOVERY_POINTS"]
        traces = {"serial": "QZQZQZQZ", "pipeline": "QQQQZZZZ", "batch": "QZ"}
        for row in rows:
            if row["engine"] == "lisp":
                row["recovery"] = points[row["sample"] - 1]
                trace = traces[row["phase"]]
                row["recovery_io"] = trace if row["recovery"] == "acknowledged" else trace[:-1]
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "samples.jsonl"

            def report(*, async_commit=False):
                path.write_text("".join(json.dumps(row) + "\n" for row in rows))
                return mixed["report"](path, async_commit=async_commit)

            phases = report()
            self.assertEqual(phases["P01.mixed.serial"]["c"]["wal_insert_bytes"], 30)
            self.assertEqual(phases["P01.mixed.batch"]["lisp"]["wal_insert_bytes"], 9000)
            self.assertEqual(phases["P01.mixed.pipeline"]["lisp"]["recovery"], list(points))
            for invalid in (True, 1.0):
                rows[1]["sample"] = invalid
                with self.assertRaises(ValueError):
                    report()
            rows[1]["sample"] = 1
            for row in rows:
                if row["engine"] == "lisp":
                    point = row.pop("recovery")
                    with self.assertRaisesRegex(ValueError, "missing recovery"):
                        report()
                    row["recovery"] = points[row["sample"] % len(points)]
                    with self.assertRaisesRegex(ValueError, "missing recovery"):
                        report()
                    row["recovery"] = point
                    trace = row.pop("recovery_io")
                    with self.assertRaisesRegex(ValueError, "message boundaries"):
                        report()
                    row["recovery_io"] = trace[:-1] if point == "acknowledged" else trace + "Z"
                    with self.assertRaisesRegex(ValueError, "message boundaries"):
                        report()
                    row["recovery_io"] = trace
            for row in rows[:2]:
                size = row.pop("wal_insert_bytes")
                with self.assertRaisesRegex(ValueError, "wal_insert_bytes"):
                    report()
                for invalid in (None, 0, -1, True):
                    row["wal_insert_bytes"] = invalid
                    with self.assertRaisesRegex(ValueError, "wal_insert_bytes"):
                        report()
                row["wal_insert_bytes"] = size

            with self.assertRaisesRegex(ValueError, "configuration"):
                report(async_commit=True)
            for row in rows:
                row["workload"].update(synchronous_commit="off", setup_synchronous_commit="on")
            with self.assertRaisesRegex(ValueError, "cannot claim crash recovery"):
                report(async_commit=True)
            for row in rows:
                row.pop("recovery", None)
                row.pop("recovery_io", None)
            with self.assertRaisesRegex(ValueError, "configuration"):
                report()
            for phase in report(async_commit=True).values():
                self.assertEqual(phase["synchronous_commit"], "off")
                self.assertNotIn("recovery", phase["lisp"])
            del rows[-1]["workload"]["synchronous_commit"]
            with self.assertRaisesRegex(ValueError, "configuration"):
                report(async_commit=True)

    def test_concurrent_diagnostics(self):
        reference = runpy.run_path(str(Path(__file__).with_name("workload-reference.py")))
        cases = list(reference["cases"](concurrent=True))
        self.assertCountEqual([case for _, case, _ in cases],
                              ["mixed", "concurrent_point_reads", "concurrent_scan"])
        workers = [dict(pid=i, cpu_ns=i * 10, ready_rss_kib=25, peak_after_kib=28)
                   for i in range(1, 5)]
        rows = [dict(engine=engine, case=name, phase=case, sample=sample, clients=4,
                     workload=reference["configuration"](options),
                     cpu_ns=100, wall_ns=200, ready_rss_kib=100, peak_before_kib=110,
                     peak_after_kib=112, peak_growth_kib=12, allocated_bytes=100, gc_cpu_ns=0,
                     **({"backends": workers} if engine == "c" else {}))
                for name, case, options in cases for sample in range(1, options.runs + 1)
                for engine in ("c", "lisp")]
        self.assertEqual(len(rows), 18)
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "samples.jsonl"

            def report(**changes):
                records = [dict(rows[0], **changes), *rows[1:]]
                path.write_text("".join(json.dumps(row) + "\n" for row in records))
                return reference["report"](path, concurrent=True)

            phases = report()
            self.assertEqual(phases["P01.memory.mixed"]["cpu"]["pairs3"], 3)
            for phase in phases.values():
                self.assertNotIn("rss", phase)
                self.assertEqual(phase["c"]["peak_kib"], 112)
                self.assertIn("per-backend", phase["c"]["rss_scope"])
                self.assertIn("session backends", phase["cpu"]["scope"])
            for invalid in (workers[:3], [workers[0]] * 4):
                with self.assertRaisesRegex(ValueError, "distinct backends"):
                    report(backends=invalid)
            for field in ("cpu_ns", "ready_rss_kib", "peak_after_kib"):
                with self.assertRaisesRegex(ValueError, "invalid backend " + field):
                    report(backends=[dict(workers[0], **{field: 1}), *workers[1:]])
            with self.assertRaisesRegex(ValueError, "four clients"):
                report(clients=3)

    def test_copy_validation(self):
        reference = runpy.run_path(str(Path(__file__).with_name("workload-reference.py")))
        frames = [(b"H", b"\0\0\3" + bytes(6)), (b"d", b"2\t2\tx\n"), (b"d", b"1\t1\tx\n"),
                  (b"c", b""), (b"C", b"COPY 2\0"), (b"Z", b"I")]

        class CopyConnection:
            def send(self, kind, query):
                self.receive = iter(frames).__next__

        self.assertEqual(reference["copy_rows"](CopyConnection(), 2), [b"1\t1\tx\n", b"2\t2\tx\n"])
        frames[1] = (b"d", b"1\t1\tx\n2\t2\tx\n")
        with self.assertRaisesRegex(ValueError, "CopyData"):
            reference["copy_rows"](CopyConnection(), 2)

    def test_single_session_diagnostics(self):
        reference = runpy.run_path(str(Path(__file__).with_name("workload-reference.py")))
        cases = list(reference["cases"]())
        self.assertEqual(len(cases), 30)
        rows = [dict(engine=engine, case=name, phase=case, sample=sample,
                     workload=reference["configuration"](options),
                     cpu_ns=100, wall_ns=200, ready_rss_kib=100, peak_before_kib=110, peak_after_kib=112,
                     peak_growth_kib=12, allocated_bytes=sample * 8, gc_cpu_ns=0,
                     plan=f"{engine} sample {sample}")
                for name, case, options in cases for sample in range(1, options.runs + 1)
                for engine in ("c", "lisp")]
        self.assertEqual(len(rows), 180)
        indexed = {"c": "Limit\n  -> Index Only Scan Backward using items_range on items\n"
                        "     Index Cond: ((grp = 0) AND (id >= 8192) AND (id < 12288))",
                   "lisp": "Limit\n  Project\n    Index Scan using items_range on items"}
        sequential = "Top-N Sort (limit 10)\n  Seq Scan on items"
        for row in rows:
            if row["phase"] == "composite_range":
                row["plan"] = indexed[row["engine"]]
            elif row["phase"] == "composite_range_seq":
                row["plan"] = sequential
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "samples.jsonl"

            def report(records):
                path.write_text("".join(json.dumps(row) + "\n" for row in records))
                return reference["report"](path)

            phases = report(rows)
            self.assertEqual(phases["P01.tracking.off.mixed_serial"]["lisp"]["allocated_bytes"], 16)
            self.assertEqual(phases["P02.timing.join"]["cpu"]["pairs3"], 3)
            self.assertEqual(phases["P02.timing.join"]["c"]["max_batch_hwm_increase_kib"], 2)
            for peak in (99, 113, float("nan")):
                with self.assertRaisesRegex(ValueError, "high-water"):
                    report(rows[:-1] + [dict(rows[-1], peak_before_kib=peak)])
            self.assertEqual(phases["P03.composite.composite_range_seq"]["c"]["plans"][2], sequential)
            for bad in (sequential, indexed["c"].replace("Index Cond:", "Filter:"),
                        indexed["c"].replace("items_range", "items_range_old")):
                with self.assertRaisesRegex(ValueError, "unexpected composite_range plan"):
                    report([dict(row, plan=bad) if row["phase"] == "composite_range"
                            and row["engine"] == "c" and row["sample"] == 2 else row for row in rows])
            with self.assertRaisesRegex(ValueError, "unexpected composite_range_seq plan"):
                report([*rows[:-1], dict(rows[-1], plan=indexed["lisp"])])
            for key in ("allocated_bytes", "gc_cpu_ns"):
                with self.assertRaisesRegex(ValueError, key):
                    report(rows[:-1] + [dict(rows[-1], **{key: -1})])
            with self.assertRaises(ValueError):
                report(rows[:-1])
            with self.assertRaises(ValueError):
                report(rows + rows[:1])
            rows[-1]["workload"]["repeat"] = 1
            with self.assertRaisesRegex(ValueError, "configuration"):
                report(rows)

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
