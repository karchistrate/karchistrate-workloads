#!/usr/bin/env python3
"""Stand-in kubectl for live-verify_test.sh: Argo CD with an app of ApplicationSets, in the
directory $FAKE. It does at once what Argo CD does over time.

argocd.json   {"root": the root Application, "sets": {name: ApplicationSet}, "live": {application: valuesObject}}
main.json     the ApplicationSets on main, as {name: ApplicationSet}
lease.json    the Lease, if there is one
job           exists while the guard Job does
log           what changed the cluster
dooms         exists: pruning would delete a Namespace. With the text "hook", one that is a hook
sick          exists: Applications on another commit than main never become healthy
"""
import json
import os
import pathlib
import sys

state = pathlib.Path(os.environ["FAKE"])
words = " ".join(a for a in sys.argv[1:] if not a.startswith("--request-timeout")).replace("-n argocd ", "")
file, main, lease, job = (state / name for name in ("argocd.json", "main.json", "lease.json", "job"))
data = json.loads(file.read_text())


def log(text):
    with open(state / "log", "a", encoding="utf-8") as out:
        print(text, file=out)


def save():
    file.write_text(json.dumps(data))


def applications():
    root, mainsets = data["root"], json.loads(main.read_text())
    paused = root["spec"]["syncPolicy"].get("automated") is None
    root["status"] = {
        "sync": {"status": "OutOfSync" if paused else "Synced", "revision": "main-commit", "comparedTo": {"source": {"targetRevision": "main"}}},
        "health": {"status": "Healthy"}, "operationState": {"phase": "Succeeded"}}
    # Back on main, it deletes what main doesn't have. Prune=confirm waits for a person, who never comes.
    if not paused and any("Prune=confirm" in s["metadata"].get("annotations", {}).get("argocd.argoproj.io/sync-options", "")
                          for name, s in data["sets"].items() if name not in mainsets):
        root["status"]["operationState"] = {"phase": "Running", "message": "waiting for pruning confirmation"}
    yield root
    # Such a root Application passes its commit on instead of its branch.
    commit = any(p["name"] == "commit" for p in root["spec"]["source"].get("helm", {}).get("parameters", []))
    for appset in (data["sets"] if paused else mainsets).values():
        prune = appset["spec"]["template"]["spec"]["syncPolicy"]["automated"]["prune"]
        for element in appset["spec"]["generators"][0]["list"]["elements"]:
            # A platform with a chart for its ApplicationSets gives them the sources itself.
            source = element.get("sources", [{"targetRevision": element.get("targetRevision"), "path": element["path"]}])[0]
            if element["name"] in data["live"]:
                source["helm"] = {"valuesObject": data["live"][element["name"]], "valueFiles": ["$values/" + element["path"] + "/db-values.yaml"]}
            pinned = source["targetRevision"] != "main"
            if commit and not pinned:
                source["targetRevision"] = "main-commit"
            doomed = pinned and not prune and (state / "dooms").exists()
            yield {
                "metadata": {"name": element["name"], "labels": {"argocd.argoproj.io/environment": "kind"}},
                "spec": {"sources": [source], "syncPolicy": {"automated": {"prune": prune}}},
                "status": {
                    "sync": {"status": "OutOfSync" if doomed else "Synced", "comparedTo": {"sources": [source]}},
                    "health": {"status": "Degraded" if pinned and (state / "sick").exists() else "Healthy"},
                    "operationState": {"phase": "Succeeded"},
                    # The second is a hook, like the databases' ObjectStores: listed so before the pin too.
                    "resources": [{"kind": "Namespace", "name": "keep", "requiresPruning": doomed,
                                   "hook": doomed and "hook" in (state / "dooms").read_text()},
                                  *([{"kind": "ObjectStore", "name": "backups", "requiresPruning": True, "hook": True}]
                                    if appset["metadata"]["name"] in mainsets else [])]}}


if words.startswith("get --raw /readyz"):
    pass
elif words.startswith("config current-context"):
    print("kind-karchistrate")
elif words.startswith("config view"):
    print("https://192.0.2.7:6443")
elif words.startswith("get nodes"):
    print(json.dumps({"items": [{"spec": {"providerID": "kind://docker/a/b"}}]}))
elif words.startswith("get lease"):
    print(lease.read_text() if lease.exists() else "", end="")
elif words.startswith(("create -f -", "replace -f -")):
    new = json.load(sys.stdin)
    new["metadata"]["resourceVersion"] = "1"
    lease.write_text(json.dumps(new))
elif words.startswith("get applicationsets"):
    print(json.dumps({"items": list(json.loads(main.read_text()).values())}))
elif words.startswith("get applications "):
    print(json.dumps({"items": list(applications())}))
elif words.startswith("get application kind-applicationsets"):
    print(json.dumps(next(applications())))
elif words.startswith("get job"):
    sys.exit(0 if job.exists() else 1)
elif words.startswith("delete -f"):
    job.unlink(missing_ok=True)
elif words.startswith("wait pod"):
    sys.exit(0 if job.exists() else 1)
elif words.startswith("patch application kind-applicationsets"):
    patch = json.loads(sys.argv[sys.argv.index("-p") + 1])
    if "operation" in patch:
        sys.exit(0)
    for key, value in patch["metadata"]["annotations"].items():
        data["root"]["metadata"]["annotations"][key] = value
        log(f"pin {value}" if value else "main")
    data["root"]["spec"]["syncPolicy"].update(patch["spec"]["syncPolicy"])
    save()
elif words.startswith("apply --server-side"):
    decoder, text = json.JSONDecoder(), sys.stdin.read().strip()
    while text:
        new, end = decoder.raw_decode(text)
        text = text[end:].strip()
        data["sets"][new["metadata"]["name"]] = new
        log(f"apply {new['metadata']['name']} prune={new['spec']['template']['spec']['syncPolicy']['automated']['prune']}")
        for element in new["spec"]["generators"][0]["list"]["elements"]:
            # What Argo CD does to a live setting when the source changes.
            live = data["live"].get(element["name"])
            same = element["sources"][0].get("helm", {}).get("valuesObject") == live if "sources" in element else element["targetRevision"] == "main"
            if live and not same:
                del data["live"][element["name"]]
                log(f"lost the setting of {element['name']}")
    save()
elif words.startswith("apply -f -"):
    (state / "guard.yaml").write_text(sys.stdin.read())
    job.touch()
else:
    sys.exit(f"the stand-in doesn't know: {words}")
