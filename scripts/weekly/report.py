#!/usr/bin/env python3
"""Turn a result.json of verify-all.sh into the text of a public GitHub issue.

Usage: report.py [--status] <result.json> <workloads checkout> <platform checkout>
  --status   one line for a commit status (live-verify.sh) instead

Both are public, and a failure in result.json can quote what a server answered. So
nothing is copied from it but the result, the date and the commits. The rest is text that
is public already or fixed here:
  suite    a name that verify-all.sh has from a file name
  stage    one of STAGES
  check    the name as the suite's source has it, in `check "<name>"` or one of the other
           CALLS. What the shell puts in for a variable or a command is shown as "…". A
           failure that matches no name in the source is only counted.
"""
import json
import pathlib
import re
import sys

STAGES = ("check", "deploy", "verify", "teardown", "create", "delete")
CALLS = re.compile(r'\b(?:check|expect|expect_error|xp_check|fail)[ \t]+"')
# What verify-all.sh compares after a suite, by its key in "changes".
COMPARED = {
    "applications": "every Application is as before",
    "restarts": "no container restarted",
    "leftovers": "nothing is left behind",
    "gone": "nothing is gone",
}
UNNAMED = "a check without a public name"
MAX_ROWS = 100


def skip_expansion(text, i):
    """The index after the shell expansion that starts at text[i] == "$" (or i + 1 if it is only a "$")."""
    pairs = {"(": ")", "{": "}"}
    following = text[i + 1 : i + 2]
    if following not in pairs:
        name = re.compile(r"\w+|[@*#?!$-]").match(text, i + 1)
        return name.end() if name else i + 1
    opening, closing, depth, i = following, pairs[following], 1, i + 2
    while i < len(text) and depth:
        if text[i] == "\\":
            i += 1
        elif text[i] == "'" and opening == "(":
            i = text.find("'", i + 1)
            if i < 0:
                return len(text)
        elif text[i] == opening:
            depth += 1
        elif text[i] == closing:
            depth -= 1
        i += 1
    return i


def read_string(text, i):
    """The double-quoted shell string whose content starts at i: its literal parts, None for each expansion."""
    parts, literal = [], ""
    while i < len(text) and text[i] != '"':
        if text[i] == "\\" and i + 1 < len(text):
            literal, i = literal + text[i + 1], i + 2
        elif text[i] == "$" and (end := skip_expansion(text, i)) > i + 1:
            parts, literal, i = parts + [literal, None], "", end
        else:
            literal, i = literal + text[i], i + 1
    return [part for part in parts + [literal] if part != ""]


def names_in(text):
    """[(regular expression, public name, number of literal characters)] of the checks in a script."""
    found = []
    for call in CALLS.finditer(text):
        parts = read_string(text, call.end())
        literal = "".join(part for part in parts if part)
        # "$1 (expected '$2' ...": how a helper reports, not the name of a check.
        if not re.search(r"[A-Za-z]{3}", literal) or "(expected " in literal:
            continue
        pattern = "".join(".*" if part is None else re.escape(part) for part in parts)
        name = "".join("…" if part is None else part for part in parts)
        # A check may add what it observed after its name.
        found.append((re.compile(rf"{pattern}(?:: .*| \(expected .*)?", re.DOTALL), name, len(literal)))
    return found


def sources(suite, workloads, platform):
    """The scripts of a suite, and the platform's scripts that it calls."""
    if suite == "fresh-cluster":  # fresh-run.sh itself: creating and deleting the cluster
        return [(workloads / "scripts/fresh-run.sh").read_text()]
    own = sorted((workloads / "examples" / suite).rglob("*.sh")) + sorted((workloads / "scripts/suites").glob(f"[0-9][0-9]-{suite}.sh"))
    texts = [path.read_text() for path in own]
    for text in list(texts):
        for script in re.findall(r"ex_platform_script ([\w./-]+)", text):
            if (platform / script).is_file():
                texts.append((platform / script).read_text())
    return texts


def public_name(failure, names):
    matches = [(size, name) for pattern, name, size in names if pattern.fullmatch(failure)]
    return max(matches)[1] if matches else UNNAMED


def rows_of(suite, workloads, platform):
    """[(suite, stage, what failed)]"""
    name = suite["name"]
    if suite["result"] in ("not run", "stopped"):
        return [(name, "", suite["result"])]
    names = [found for text in sources(name, workloads, platform) for found in names_in(text)]
    rows = []
    for stage in suite.get("stages", []):
        if stage["result"] == "passed" or stage["name"] not in STAGES:
            continue
        prefix = f"{stage['name']}: "
        for failure in (f[len(prefix):] for f in suite["failures"] if f.startswith(prefix)):
            if failure.startswith("stopped after the limit of "):
                what = "stopped by its time limit"
            elif re.match(r"Error: |exit code \d+$", failure):
                what = "stopped with an error"
            else:
                what = f"`{public_name(failure, names)}`"
            rows.append((name, stage["name"], what))
    rows += [(name, "afterwards", f"`{text}`") for key, text in COMPARED.items() if suite.get("changes", {}).get(key)]
    return rows or [(name, "", "failed")]


def cell(text):
    # The one character that ends a cell, also inside code. Names are code, so "@" and "#" do nothing.
    return text.replace("|", "\\|").replace("\n", " ")


def report(result, workloads, platform):
    suites = result["suites"]
    passed = sum(suite["result"] == "passed" for suite in suites)
    commits = [("workloads", result["workloads"]["commit"]), ("platform", result["platform"]["deployed"])]
    head = [f"{passed} of {len(suites)} suites passed", result["started"][:10]]
    head += [f"{repo} {commit}" for repo, commit in commits if re.fullmatch(r"[0-9a-f]{40}", commit)]
    lines = [" · ".join(head)]
    rows = [row for suite in suites if suite["result"] != "passed" for row in rows_of(suite, workloads, platform)]
    if rows:
        lines += ["", "| Suite | Stage | Failed |", "|---|---|---|"]
        unique = list(dict.fromkeys(rows))
        for row in unique[:MAX_ROWS]:
            times = f" (×{rows.count(row)})" if rows.count(row) > 1 else ""
            lines.append(f"| {row[0]} | {row[1]} | {cell(row[2])}{times} |")
        if len(unique) > MAX_ROWS:
            lines += ["", f"And {len(unique) - MAX_ROWS} more."]
    return "\n".join(lines) + "\n"


def status(result, workloads, platform):
    """The same names in one line. GitHub cuts it at 140 characters, so the count comes first."""
    suites = result["suites"]
    failed = [suite for suite in suites if suite["result"] != "passed"]
    line = f"{len(suites) - len(failed)} of {len(suites)} suites passed"
    rows = dict.fromkeys(row for suite in failed for row in rows_of(suite, workloads, platform))
    names = [" ".join(part for part in row if part).replace("`", "") for row in rows]
    return line + (f". Failed: {'; '.join(names)}" if names else "") + "\n"


if __name__ == "__main__":
    arguments = [argument for argument in sys.argv[1:] if argument != "--status"]
    if len(arguments) != 3:
        sys.exit("Usage: report.py [--status] <result.json> <workloads checkout> <platform checkout>")
    with open(arguments[0], encoding="utf-8") as file:
        text = (status if "--status" in sys.argv else report)(json.load(file), *map(pathlib.Path, arguments[1:]))
    print(text, end="")
