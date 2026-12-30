#!/usr/bin/env python3
"""Which suites test the changed paths of a branch (platform.map, workloads.map).

Usage:
  suites.py <map> <clone> <base> <commit> <suite>...   the plan, as JSON
  suites.py --check <map> <clone> <suite>...           every file of the clone has a line
<suite>...: all names, as verify-all.sh --list prints them.

The plan: suites (in the order of <suite>...), quick, pin, and the paths by what the run
does with them: refused, untested (deployed by hand), unknown (no line in the map).
"""
import json
import pathlib
import re
import subprocess
import sys

SETTINGS = "infrastructure/environments/kind/settings.yaml"  # platform docs/adr/0013
HOW = ("pin", "data", "refuse", "clone", "hand", "none")
# A changed line that moves a product to another version. An image can also stand behind any other key.
VERSION = re.compile(r"^[-+]\s*(?:-\s*)?(?:(?:image|imageName|tag|version|metadataVersion|digest)\s*:|.*(?:@sha256:|\bghcr\.io/))")


def git(clone, *args):
    return subprocess.run(["git", "-C", clone, *args], check=True, capture_output=True, text=True).stdout


def pattern(glob):
    parts = re.split(r"(\*\*/|\*\*|\*|\{suite\})", glob)
    special = {"**/": "(?:.*/)?", "**": ".*", "*": "[^/]*", "{suite}": r"(?P<suite>[0-9][0-9]-[a-z0-9-]+)"}
    return re.compile("".join(special.get(part) or re.escape(part) for part in parts))


def read_map(path, known):
    rules, groups = [], {"all": known, "-": []}
    for number, line in enumerate(pathlib.Path(path).read_text().splitlines(), 1):
        words = line.split("#")[0].split()
        if len(words) > 1 and words[1] == "=":
            groups[words[0]] = words[2:]
        elif words:
            if len(words) < 3 or words[1] not in HOW:
                sys.exit(f"{path}:{number}: <path> <how> <suites>")
            rules.append((pattern(words[0]), words[1], words[2:]))
    wrong = {s for _, _, suites in rules for name in suites for s in groups.get(name, [name])}
    wrong |= {s for group in groups.values() for s in group}
    wrong -= {*known, "full", "{suite}"}
    if wrong:
        sys.exit(f"{path}: no such suite: {', '.join(sorted(wrong))}")
    return rules, groups


def rule_of(path, rules):
    for regex, how, suites in rules:
        if match := regex.fullmatch(path):
            name = match.groupdict().get("suite") or ""
            return how, [s.replace("{suite}", name) for s in suites]
    return None


def upgrades(clone, base, commit, path):
    """Whether an image or a version changes in this file. The same image, written with a setting, is no change."""
    settings = {}
    if git(clone, "ls-tree", "--name-only", commit, "--", SETTINGS):
        settings = dict(re.findall(r"^\s+(\w+):[ \t]*[\"']?([^\s\"'#]+)", git(clone, "show", f"{commit}:{SETTINGS}"), re.MULTILINE))
    diff = git(clone, "diff", "--unified=0", "--no-renames", base, commit, "--", f":(literal){path}")
    diff = re.sub(r"\$\{settings\.(\w+)\}", lambda match: settings.get(match[1], match[0]), diff)
    diff = re.sub(r"[ \t]+#.*|[\"' \t]", "", diff)
    # Two lines are one image, wherever it is split.
    diff = re.sub(r"^([-+])registry:(.+)\n\1repository:", r"\1image:\2/", diff, flags=re.MULTILINE)
    versions = {"+": [], "-": []}
    for line in diff.splitlines():
        if not line.startswith(("+++", "---")) and VERSION.match(line):
            versions[line[0]].append(line[1:])
    return sorted(versions["+"]) != sorted(versions["-"])


def plan(map_file, clone, base, commit, known):
    rules, groups = read_map(map_file, known)
    platform_suites = {re.sub("^[0-9][0-9]-", "", s): s for s in known}
    found, result = set(), {"pin": False, "refused": [], "untested": [], "unknown": []}
    # --no-renames: the old and the new path both count.
    changed = git(clone, "diff", "--name-only", "--no-renames", "-z", base, commit).split("\0")[:-1]
    for path in changed:
        how, suites = rule_of(path, rules) or ("unknown", ["all"])
        if how == "unknown":
            result["unknown"].append(path)
        elif how == "hand":
            result["untested"].append(path)
        elif how == "refuse":
            result["refused"].append(path)
        elif how == "data":
            if upgrades(clone, base, commit, path):
                result["refused"].append(path)
        # Something new under infrastructure/ is most likely deployed.
        if how in ("pin", "data") or (how == "unknown" and path.startswith("infrastructure/")):
            result["pin"] = True
        for name in suites:
            for suite in groups.get(name, [name]):
                # A file scripts/suites/<NN>-<name>.sh is the suite <name>.
                found.add(suite if suite in known else platform_suites.get(re.sub("^[0-9][0-9]-", "", suite), suite))
    result["quick"] = "full" not in found
    found.discard("full")
    if found or result["pin"]:
        found.add("argocd")
    # A suite that the branch deletes can't run.
    result["suites"] = [suite for suite in known if suite in found]
    return result


def main(args):
    if len(args) >= 4 and args[0] == "--check":
        rules, _ = read_map(args[1], args[3:])
        missing = [path for path in git(args[2], "ls-files", "-z").split("\0")[:-1] if not rule_of(path, rules)]
        print(*missing, sep="\n", end="\n" if missing else "")
        return 1 if missing else 0
    if len(args) >= 5:
        print(json.dumps(plan(args[0], args[1], args[2], args[3], args[4:])))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
