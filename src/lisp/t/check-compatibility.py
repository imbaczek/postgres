#!/usr/bin/env python3
"""Check the offline inventory against the recorded Git tree without running its SQL."""

import io
import json
import re
import subprocess
from collections import Counter
from pathlib import Path, PurePosixPath
from urllib.parse import parse_qs
from xml.etree.ElementTree import TreeBuilder
from xml.parsers.expat import ParserCreate


ROOT = Path(__file__).resolve().parents[3]
LISP = ROOT / "src/lisp"
MANUAL = "doc/src/sgml/"
STATES = {
    "matrix": "FPSMN", "keywords": "FP", "conditions": "FPMN",
    "waits": "FPM", "standard": "YU",
}
OUTLINE_TAGS = {
    "preface", "chapter", "appendix", "reference", "refentry", "bibliography",
    "sect1", "sect2", "sect3", "sect4",
}


def git(*args, stdin=None):
    return subprocess.check_output(["git", *args], input=stdin, cwd=ROOT)


def source_files(revision, refs):
    """Read the recorded tree so links and manual lines stay tied to the same snapshot."""
    assert re.fullmatch("[0-9a-f]{40}", revision)
    paths = git("ls-tree", "-r", "--name-only", revision, MANUAL).decode().splitlines()
    files = {path for path in paths if path.endswith(".sgml") or "/keywords/sql" in path}
    files.update(("src/include/parser/kwlist.h", "src/backend/utils/errcodes.txt",
                  "src/backend/utils/activity/wait_event_names.txt", "src/backend/catalog/sql_features.txt"))
    files.update(ref.partition(":")[0] for ref in refs)
    batch = "".join(f"{revision}:{path}\n" for path in sorted(files)).encode()
    output = io.BytesIO(git("cat-file", "--batch", stdin=batch))
    sources = {}
    for path in sorted(files):
        header = output.readline().split()
        assert len(header) == 3 and header[1] == b"blob", path
        sources[path] = output.read(int(header[2]))
        assert output.read(1) == b"\n", path
    sizes = {path: len(data.splitlines()) for path, data in sources.items()}
    for ref in refs:
        path, sep, line = ref.partition(":")
        if sep:
            assert 0 < int(line) <= sizes[path], ref
    return sources


def parse_fragment(body, include):
    """Keep the original file's start lines, including lines above the book."""
    parser, builder = ParserCreate(), TreeBuilder()

    def start(tag, attrs):
        attrs["_line"] = parser.CurrentLineNumber
        builder.start(tag, attrs)

    parser.StartElementHandler = start
    parser.EndElementHandler = builder.end
    parser.CharacterDataHandler = builder.data
    body = re.sub(r"<!DOCTYPE.*?\]>", lambda m: "\n" * m[0].count("\n"), body, flags=re.S)
    body = re.sub(r"&([-\w.]+);", include, body)
    parser.Parse("<wrapper>" + body + "</wrapper>", True)
    return builder.close()


def manual_locations(sources, anchors):
    """Follow DocBook inclusions in reading order and verify each link's enclosing section."""
    sgml = {path[len(MANUAL):]: body.decode() for path, body in sources.items()
            if path.startswith(MANUAL) and path.endswith(".sgml")}
    lists = ("filelist.sgml", "ref/allfiles.sgml", "func/allfiles.sgml")
    files = {"reference": "reference.sgml"}
    for path in lists:
        for key, name in re.findall(r'<!ENTITY\s+([-\w]+)\s+SYSTEM\s+"([^"]+)"', sgml[path]):
            files[key] = str(PurePosixPath(path).with_name(name))
    headings, owners, signatures = {}, {}, set()
    visited = set(lists)

    def include(match):
        # The manual's headings use &mdash;. Generated tables are checked separately.
        if match[1] == "mdash":
            return "—"
        name = files.get(match[1])
        return f'<include-source path="{name}"/>' if name in sgml else ""

    def visit(path, parent):
        assert path not in visited, path
        visited.add(path)
        walk(parse_fragment(sgml[path], include), path, parent, False)

    def walk(node, path, parent, in_header):
        tag = node.tag
        if tag == "include-source":
            visit(node.get("path"), parent)
            return
        ref = f"{path}:{node.get('_line')}"
        if tag in OUTLINE_TAGS:
            key = node.attrib["id"]
            names = node.findall("refnamediv/refname" if tag == "refentry" else "title")
            title = " / ".join(" ".join("".join(n.itertext()).split()) for n in names)
            assert title and key not in headings, ref
            headings[key] = [parent, tag, title, ref]
            parent = key
        if ref in anchors:
            owners[ref] = parent
        # Do not count signature markup in table headers as function entries.
        if not in_header and tag == "para" and node.get("role") == "func_signature":
            signatures.add(ref)
        for child in node:
            walk(child, path, parent, in_header or tag == "thead")

    visit("postgres.sgml", "")
    assert visited == sgml.keys(), sgml.keys() - visited
    assert owners == anchors, set(anchors.items()) - set(owners.items())
    return headings, signatures


def check_manual(data, sources, features):
    outline, anchors = data["outline"], data["anchors"]
    headings, signatures = manual_locations(sources, anchors)
    assert list(outline) == list(headings), "manual order or contents changed"
    for key, heading in headings.items():
        assert heading == outline[key], (key, heading, outline[key])
    assert signatures <= anchors.keys(), signatures - anchors.keys()
    covered = set()
    for row in features:
        for ref in row["doc"]:
            key = anchors[ref]
            # A link covers its enclosing section and each of its ancestors.
            while key and key not in covered:
                covered.add(key)
                key = outline[key][0]
    assert covered == outline.keys(), outline.keys() - covered
    commands = {key for key, (parent, tag, _, _) in outline.items()
                if parent == "sql-commands" and tag == "refentry"}
    assert commands == {row["id"] for row in features if row["area"] == "SQL commands"}
    settings = re.findall(r"<term>\s*<varname>([\w.]+)</varname>", sources[MANUAL + "config.sgml"].decode())
    assert set(settings) == {row["name"] for row in features if row["area"] == "Configuration"}
    print(f"{len(headings)} headings, {len(signatures)} signature blocks, "
          f"{len(commands)} SQL commands, {len(set(settings))} settings")


def check_indexes(sources, rows):
    """Compare secondary indexes with the inputs to the manual's generated tables."""
    keywords = re.findall(r'PG_KEYWORD\("(\w+)"', sources["src/include/parser/kwlist.h"].decode())
    words = {word.upper() for word in keywords}
    for path, body in sources.items():
        if path.startswith(MANUAL + "keywords/sql"):
            words.update(body.decode().split())
    assert words == {r["name"] for r in rows if r.get("lens") == "keywords"}
    errors = sources["src/backend/utils/errcodes.txt"].decode()
    codes = re.findall(r"^(\w{5})[ \t]+\w[ \t]+\w+[ \t]+([a-z]\w+)", errors, flags=re.M)
    assert {f"{c} · {n}" for c, n in codes} == {r["name"] for r in rows if r.get("lens") == "conditions"}
    events = set()
    for line in sources["src/backend/utils/activity/wait_event_names.txt"].decode().splitlines():
        if line.startswith("Section: ClassName"):
            group = line.split(" - WaitEvent")[1]
        elif re.match(r'^\w+\s+"', line):
            name = line.split()[0].replace("_", "").lower()
            events.add(f"{group} / {name}")
    assert {e.casefold() for e in events} == {r["name"].casefold() for r in rows if r.get("lens") == "waits"}
    standard = {}
    for line in sources["src/backend/catalog/sql_features.txt"].decode().splitlines():
        code, _, subcode, _, supported, _ = line.split("\t")
        key = code + ("-" + subcode if subcode else "")
        standard["standard." + key] = {"YES": "Y", "NO": "U"}[supported]
    assert standard == {r["id"]: r["status"] for r in rows if r.get("lens") == "standard"}


def check_summary(data, features, index):
    assert data["revision"] in index and f"{len(features):,} feature entries" in index
    assert f"{len(data['checks']):,} recorded observations" in index
    counts = Counter(r["status"] for r in features)
    for code, label in zip("FPSMN", ("Full / parity", "Partial", "Stub / planned", "Missing", "N/A · internal")):
        assert f"| {label} | {counts[code]:,} |" in index, label
    labels = {"keywords": "keywords", "conditions": "condition names", "waits": "wait events",
              "standard": "SQL:2023 identifiers"}
    sizes = Counter(r.get("lens") for r in data["rows"])
    for key, label in labels.items():
        assert f"[{sizes[key]:,} {label}](compatibility.html#view={key})" in index, key
    tags = Counter(row[1] for row in data["outline"].values())
    sections = sum(n for tag, n in tags.items() if tag.startswith("sect"))
    text = " ".join(index.split())
    for n, label in [(tags["chapter"], "chapters"), (tags["appendix"], "appendices"),
                     (sections, "numbered sections"), (tags["refentry"], "reference pages")]:
        assert f"{n:,} {label}" in text, label
    commands = Counter(r["status"] for r in features if r["area"] == "SQL commands")
    assert (f"Of {sum(commands.values())} command pages, {commands['F']} matched within scope, "
            f"{commands['P']} have working subsets and {commands['M']} were missing.") in text
    gucs = Counter(r["status"] for r in features if r["area"] == "Configuration")
    assert (f"SHOW recognized {gucs['F'] + gucs['P'] + gucs['S']} of {sum(gucs.values())} settings, "
            f"including {gucs['S']} stubs.") in text
    views = [r for r in features if r["area"] == "Information schema"]
    available = sum(r["status"] in ("F", "P") for r in views)
    assert f"{available} of {len(views)} documented information schema views are queryable." in text
    for view in views:
        # A successful lookup is necessary but does not establish row parity.
        key = view["id"]
        name = view["name"]
        assert key in view["check"], key
        query, descriptor, kind, _ = data["checks"][key]
        assert kind == "SQL" and query == f"SELECT * FROM {name} LIMIT 0", key
        if view["status"] in ("F", "P"):
            assert descriptor.startswith("Matched "), key
            count = key + ".n"
            assert count in view["check"] and data["checks"][count][0] == f"SELECT count(*) FROM {name}", key
            examples = (data["checks"][k] for k in view["check"] if k not in (key, count))
            assert any(kind == "SQL" and name in query and result.startswith("Matched text rows")
                       and "(0 rows)" not in result for query, result, kind, _ in examples), key


def check_index_links(data, features, ids):
    index = (LISP / "COMPATIBILITY.md").read_text(encoding="utf-8")
    check_summary(data, features, index)
    outline = data["outline"]
    choices = {"view": STATES, "area": {r["area"] for r in features}, "id": ids,
               "chapter": {k for k, v in outline.items() if not v[0]}, "section": outline}
    readme = (LISP / "README.md").read_text(encoding="utf-8")
    roadmap = (LISP / "TODO-compatibility.md").read_text(encoding="utf-8")
    for query in re.findall(r"\]\(compatibility\.html#([^)]+)\)", index + readme + roadmap):
        params = parse_qs(query, strict_parsing=True, keep_blank_values=True)
        for key, values in params.items():
            assert len(values) == 1 and values[0] in choices[key], query
        if "section" in params:
            key = params["section"][0]
            while outline[key][0]:
                key = outline[key][0]
            assert params["chapter"] == [key], query


def main():
    if not __debug__:
        raise SystemExit("Run without -O so that checks are enabled")
    html = (LISP / "compatibility.html").read_text(encoding="utf-8")
    raw = html.split('<script id="inventory" type="application/json">')[1].split("</script>")[0]
    data = json.loads(raw)
    rows = data["rows"]
    ids = {row["id"]: row for row in rows}
    assert len(rows) == len(ids), "duplicate row ID"
    features = [row for row in rows if "lens" not in row]
    for row in rows:
        status = row["status"]
        assert len(status) == 1 and status in STATES[row.get("lens", "matrix")], row["id"]
        assert row["name"] and row["area"] and row["note"] and row["doc"], row["id"]
        assert row["ref"], row["id"]
        if row.get("lens", "matrix") == "matrix" and status == "F":
            assert row["check"], row["id"]
        if row.get("lens") == "standard":
            assert row["related"] and all("lens" not in ids[key] for key in row["related"]), row["id"]
    assert data["anchors"].keys() == {doc for r in rows for doc in r["doc"]}
    assert data["checks"].keys() == {key for r in rows for key in r.get("check", [])}
    assert data["fixtures"].keys() == {v[3] for v in data["checks"].values() if v[3]}
    for query, result, kind, _ in data["checks"].values():
        assert query and result and kind in ("SQL", "Wire", "CLI", "Client", "Catalog"), query
    for name, description, steps in data["fixtures"].values():
        assert name and description and isinstance(steps, list) and all(isinstance(s, str) for s in steps), name
    refs = {ref for r in rows for ref in r.get("ref", [])}
    refs.update(MANUAL + path for path in data["anchors"])
    sources = source_files(data["revision"], refs)
    check_manual(data, sources, features)
    check_indexes(sources, rows)
    check_index_links(data, features, ids)
    print(f"{len(features)} features, {len(rows) - len(features)} index entries, "
          f"{len(data['checks'])} observations, {len(refs)} references OK")


if __name__ == "__main__":
    main()
