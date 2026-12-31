#!/usr/bin/env python3
"""Stand-in kubectl for verify-all_test.sh: a cluster in the directory $FAKE_CLUSTER.

apps.json    {name: "sync/health"}
objects      one "Kind namespace/name [example label]" per line
restarts     restarts of the one container
lease.json   the Lease, if there is one
down         if it exists, every call fails
"""
import json
import os
import pathlib
import sys

root = pathlib.Path(os.environ["FAKE_CLUSTER"])
args = sys.argv[1:]
label = "examples.platform.karchistrate.dev/name"


def fail(message):
    print(f"Error from server: {message}", file=sys.stderr)
    sys.exit(1)


if (root / "down").exists():
    fail("connection refused")
words = " ".join(args)
lease = root / "lease.json"

if args[0] == "ate":
    print("v0")
elif words.startswith("config current-context"):
    print("kind-karchistrate")
elif words.startswith("api-resources"):
    print("pods\nconfigmaps\napplications.argoproj.io\nleases.coordination.k8s.io")
elif words.startswith("get nodes"):
    print(json.dumps({"items": [{"spec": {"providerID": "kind://docker/a/b"}}]}))
elif "get lease" in words:
    if lease.exists():
        print(lease.read_text())
elif "create -f -" in words or "replace -f -" in words:
    new = json.load(sys.stdin)
    if "create" in args and lease.exists():
        fail("AlreadyExists")
    version = 0
    if "replace" in args:
        version = int(json.loads(lease.read_text())["metadata"]["resourceVersion"])
        if str(version) != new["metadata"]["resourceVersion"]:
            fail("Conflict")
    new["metadata"]["resourceVersion"] = str(version + 1)
    lease.write_text(json.dumps(new))
elif "get application kind-applicationsets" in words:
    print(json.dumps({"metadata": {}, "spec": {"source": {"helm": {"valuesObject": {"settings": {"domain": "platform.example.test"}}}}},
                      "status": {"sync": {"revision": "deployed-commit"}}}))
elif "get applications" in words:
    apps = json.loads((root / "apps.json").read_text())
    print(json.dumps({"items": [
        {"metadata": {"name": name}, "status": {"sync": {"status": state.split("/")[0]}, "health": {"status": state.split("/")[1]}}}
        for name, state in apps.items()]}))
elif words.startswith("get pods "):
    count = int((root / "restarts").read_text())
    print(json.dumps({"items": [{
        "metadata": {"namespace": "ns", "name": "pod", "uid": "u", "ownerReferences": [{}]},
        "status": {"containerStatuses": [{
            "name": "main", "restartCount": count,
            "lastState": {"terminated": {"reason": "OOMKilled", "exitCode": 137, "finishedAt": "now"}}}]}}]}))
elif args[0] == "get" and "configmaps" in args[1]:
    lines = [line.split() for line in (root / "objects").read_text().splitlines()]
    if "-l" in args:
        print(json.dumps({"items": [{"metadata": {"labels": {label: line[2]}}} for line in lines if len(line) > 2]}))
    else:
        for line in lines:
            print(line[0], *line[1].split("/"), sep="   ")
else:
    fail(f"the stand-in doesn't know: {words}")
