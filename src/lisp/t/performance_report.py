"""Validate the entire P01–P11 manifest before scoring a baseline."""
import collections
import csv
import json
import math
from pathlib import Path
import runpy
import sys
from statistics import median


def check_point(row, command):
    def option(flag, default):
        return command[command.index(flag) + 1] if flag in command else default

    key = option("--key-type", "varchar(127)")
    lengths = ([int(option("--min-length", 60)), int(option("--max-length", 127))]
               if key in ("text", "varchar(127)") else None)
    if (row["key_type"] != key or row["prepared"] != ("--no-prepared" not in command)
            or row["pipeline_depth"] != int(option("--pipeline-depth", 1))
            or row["rows"] != 50000 or row["reads"] != 3000 or row["lengths"] != lengths
            or row["multibyte"] != ("--multibyte" in command)):
        raise ValueError("point configuration differs from manifest")


def read_batches(path, job):
    rows = {}
    point = job["command"][0] == "varchar-point-read"
    first = 0 if job["command"][0] in ("varchar-point-read", "performance-suite", "hash-join-fixed-width") else 1
    samples = range(first, first + job["batches"])
    expected = {(phase, sample, engine) for phase in job["labels"] for sample in samples
                for engine in ("c", "lisp")}
    for line in path.read_text().splitlines():
        row = json.loads(line)
        if "unsupported" in row:
            raise ValueError(row["unsupported"])
        if point and row.get("stage") == "seed":
            continue
        if point:
            check_point(row, job["command"])
            if type(row["misses"]) is not bool:
                raise ValueError("invalid point outcome")
            phase = "miss" if row["misses"] else "hit"
            cpu, wall = row["server_cpu_ns"], row["seconds"] * 1e9
        else:
            phase = row["case"] + "." + row["phase"]
            cpu, wall = row["cpu_ns"], row["wall_ns"]
        key = phase, row["sample"], row["engine"]
        if key in rows or key not in expected:
            raise ValueError(f"duplicate or unexpected {key}")
        ready, peak, growth = row["ready_rss_kib"], row["peak_after_kib"], row["peak_growth_kib"]
        if not all(map(math.isfinite, (cpu, wall, ready, peak, growth))):
            raise ValueError(f"nonfinite counters for {key}")
        if not (cpu > 0 and wall > 0 and peak >= ready > 0 and growth == peak - ready):
            raise ValueError(f"invalid counters for {key}")
        if (row.get("case") in ("parameterized_index", "lateral_index") and row["engine"] == "lisp"
                and "Index Scan using hold_r_key" not in str(row["workload"]["plan"])):
            raise ValueError(f"missing inner index scan for {key}")
        rows[key] = dict(cpu_ms=cpu / 1e6, wall_ms=wall / 1e6,
                         ready_kib=ready, peak_kib=peak, growth_kib=growth)
    if rows.keys() != expected:
        raise ValueError(f"missing {sorted(expected - rows.keys())}")
    return {phase: [(rows[phase, i, "c"], rows[phase, i, "lisp"]) for i in samples]
            for phase in job["labels"]}


def summarize(pairs, count):
    complete = len(pairs) == count
    result = dict(expected=count, observed=len(pairs), complete=complete)
    for metric, key in (("cpu", "cpu_ms"), ("rss", "growth_kib")):
        values = [lisp[key] / c[key] for c, lisp in pairs if c[key] > 0]
        defined = len(values) == count
        result[metric] = dict(median=median(values) if defined else None,
                              worst=max(values) if defined else None,
                              zero_reference=len(pairs) - len(values))
        for limit in (2, 3):
            passes = sum(lisp[key] <= limit * c[key] for c, lisp in pairs)
            result[metric][f"pairs{limit}"] = passes
            result[metric][f"pass{limit}"] = complete and passes == count
    for i, engine in enumerate(("c", "lisp")):
        result[engine] = {key: (max if key == "peak_kib" else median)(p[i][key] for p in pairs)
                          for key in ("cpu_ms", "wall_ms", "ready_kib", "peak_kib", "growth_kib")} if pairs else {}
    return result


def totals(phases):
    result = dict(phases=len(phases), pairs=sum(p["expected"] for p in phases),
                  observed=sum(p["observed"] for p in phases))
    for limit in (2, 3):
        for metric in ("cpu", "rss"):
            for name in ("pairs", "pass"):
                field = f"{name}{limit}"
                result[metric + "_" + field] = sum(p[metric][field] for p in phases)
        result[f"both{limit}"] = sum(p["cpu"][f"pass{limit}"] and p["rss"][f"pass{limit}"] for p in phases)
    return result


def validate_diagnostic(path, name, job):
    # The assertion-only statistics test is silent on success.
    if name == "P01.statistics":
        return
    command = job["command"]
    if command[0] in ("workload-memory", "concurrent-index-memory"):
        results = json.loads(path.read_text())["results"]
        expected = {command[i + 1] for i, arg in enumerate(command) if arg == "--case"}
        if name == "P01.memory":
            expected = set("scan point_reads sort aggregate join copy_out heap_insert indexed_insert "
                           "update delete mixed toast".split())
        elif name == "P04.concurrent":
            expected = {"distinct_unique", "four_equal_key_groups"}
        if results.keys() != expected or any(len(v["samples"]) != 3 for v in results.values()):
            raise ValueError("incomplete memory diagnostics")
        return
    rows = [json.loads(line) for line in path.read_text().splitlines()]
    if name == "P06.reference":
        keys = collections.defaultdict(set)
        for row in rows:
            keys[row["engine"]].add(tuple(row.get(k) for k in ("index_available", "predicate", "key_type", "stats")))
        if len(rows) != 118 or len(keys["c"]) != 59 or keys["c"] != keys["lisp"]:
            raise ValueError("unpaired or repeated plan checks")
        return
    identity = {
        "btree-range-memory": ("variant", "selectivity_basis_points", "limit"),
        "expression-index-memory": (("concurrent", "sample") if name == "P04.external"
                                    else ("variant", "percentage", "phase")),
        "hash-join-memory": ("algorithm", "work_mem", "sample"),
        "hash-join-holdout": ("case", "sample"),
    }.get(command[0])
    if identity and len({tuple(row[k] for k in identity) for row in rows}) != len(rows):
        raise ValueError("duplicate diagnostic records")
    if name == "P06.execution" and collections.Counter(row["case"] for row in rows) != {
            "narrow_range": 3, "range_residual": 3, "numeric_join": 3}:
        raise ValueError("missing execution samples")
    counts = {"P03.range": 45, "P03.writer": 3, "P04.expression": 32, "P04.external": 6,
              "P05.probe": 2, "P05.build": 1, "P05.wide": 2, "P05.single": 2, "P05.loops": 6,
              "P05.allocations": 48, "P06.execution": 9}
    expected = counts.get(name, 3)
    if len(rows) != expected:
        raise ValueError(f"expected {expected} diagnostic records, found {len(rows)}")


def write_phases(path, phases):
    """Emit the same flat table for the checked-in baseline and later runs."""
    with path.open("w", newline="") as stream:
        writer = None
        for name, phase in phases.items():
            row = dict(phase=name, expected=phase["expected"], observed=phase["observed"])
            for metric in ("cpu", "rss"):
                for key in ("median", "worst", "pairs3", "pairs2"):
                    row[metric + "_" + key] = phase[metric][key]
            for engine in ("c", "lisp"):
                for key in ("cpu_ms", "wall_ms", "ready_kib", "peak_kib", "growth_kib"):
                    row[engine + "_" + key] = phase[engine].get(key)
            if writer is None:
                writer = csv.DictWriter(stream, row.keys(), lineterminator="\n")
                writer.writeheader()
            writer.writerow({k: round(v, 6) if isinstance(v, float) else v for k, v in row.items()})


def report(directory, suite):
    if json.loads((directory / "manifest.json").read_text()) != suite:
        raise ValueError("manifest differs from the frozen suite")
    jobs = suite["jobs"]
    statuses = {}
    for line in (directory / "status.jsonl").read_text().splitlines():
        row = json.loads(line)
        name = row["name"]
        if name in statuses or name not in jobs:
            raise ValueError(f"duplicate or unknown job {name}")
        statuses[name] = row["status"]
    errors, diagnostics = {}, {}
    samples = collections.defaultdict(list)
    counts = collections.Counter()
    for name, job in jobs.items():
        group = name.rsplit(".", 1)[0]
        for label in job["labels"]:
            counts[group + "/" + label] += job["batches"]
        path = directory / (name + ".jsonl")
        if not job["labels"]:
            diagnostics[name] = False
        try:
            if statuses.get(name) != 0:
                raise ValueError(f"exit status {statuses.get(name)}")
            if job["labels"]:
                for label, rows in read_batches(path, job).items():
                    samples[group + "/" + label].extend(rows)
            else:
                validate_diagnostic(path, name, job)
                diagnostics[name] = True
        except (ValueError, KeyError, TypeError, OSError) as exc:
            errors[name] = str(exc)
    phases = {name: summarize(samples[name], count) for name, count in counts.items()}
    groups = sorted({name.split(".")[0] for name in phases})
    scores = {group: totals([p for name, p in phases.items() if name.startswith(group + ".")])
              for group in groups}
    overall = totals(list(phases.values()))
    if (overall["phases"], overall["pairs"], len(diagnostics)) != (167, 1285, 29):
        raise ValueError("v1 denominators changed")
    overall["diagnostics_passed"] = sum(diagnostics.values())
    overall["diagnostics_expected"] = len(diagnostics)
    result = dict(overall=overall, groups=scores, errors=errors, diagnostics=diagnostics, phases=phases)
    (directory / "report.json").write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    write_phases(directory / "phases.csv", phases)
    print(overall, flush=True)
    if errors:
        raise SystemExit(f"{len(errors)} incomplete jobs, see report.json")


if __name__ == "__main__":
    frozen = runpy.run_path(str(Path(__file__).with_name("performance-suite.py")))["manifest"]
    report(Path(sys.argv[1]), frozen())
