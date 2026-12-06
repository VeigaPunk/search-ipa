#!/usr/bin/env python3
"""Prints summary.json of an `ipa-smoke` run: which release and asset, which binary ran, the launch
check and the result of each release smoke test. Reads the files the workflow wrote in <out-dir>
(release.json, retarget.json, launch.json, xcresult-*.json) and its environment."""
import json
import os
import sys
from pathlib import Path

out = Path(sys.argv[1])
env = os.environ


def load(name):
    try:
        return json.loads((out / name).read_text())
    except (OSError, ValueError):
        return None


def test_cases(node, found):
    if node.get("nodeType") == "Test Case":
        failures = [c.get("name", "") for c in node.get("children", []) if c.get("nodeType") == "Failure Message"]
        found.append({"name": node.get("name"), "result": node.get("result"), "duration": node.get("duration"), "failures": failures})
    for child in node.get("children", []):
        test_cases(child, found)
    return found


kind = env.get("BINARY_KIND", "none")
if kind == "published":
    binary = ("published IPA: the release asset's own code, retargeted to the iOS Simulator (LC_BUILD_VERSION platform), "
              "bundle id changed, simulator entitlement sections added (application-identifier), ad-hoc re-signed")
elif kind == "fallback":
    binary = (f"same source, not the published binary: Release simulator build of {env.get('TAG')} "
              f"(commit {env.get('FALLBACK_COMMIT')})")
else:
    binary = "none: the app did not launch"

summary_doc = load("xcresult-summary.json") or {}
tests_doc = load("xcresult-tests.json") or {}
cases = []
for node in tests_doc.get("testNodes", []):
    test_cases(node, cases)

print(json.dumps({
    "tag": env.get("TAG"),
    "release_url": env.get("RELEASE_URL"),
    "asset": {
        "name": env.get("ASSET_FILE"),
        "url": env.get("ASSET_URL"),
        "size": int(env["ASSET_SIZE"]) if env.get("ASSET_SIZE", "").isdigit() else None,
        "sha256": env.get("ASSET_SHA256") or None,
        "release_digest": env.get("ASSET_DIGEST") or None,
        "digest_matches": bool(env.get("ASSET_SHA256")) and env.get("ASSET_SHA256") == env.get("ASSET_DIGEST"),
    },
    "binary_ran": kind,
    "binary": binary,
    "retarget": load("retarget.json"),
    "launch": load("launch.json"),
    "simulator": {"device": env.get("SIM_NAME"), "runtime": env.get("SIM_RUNTIME"), "xcode": env.get("XCODE")},
    "steps": {
        "retarget": env.get("RETARGET_OUTCOME"),
        "install_and_launch_published": env.get("PUBLISHED_OUTCOME"),
        "fallback_build": env.get("FALLBACK_OUTCOME"),
        "smoke_tests": env.get("SMOKE_OUTCOME"),
    },
    "tests": {
        "result": summary_doc.get("result"),
        "passed": summary_doc.get("passedTests"),
        "failed": summary_doc.get("failedTests"),
        "skipped": summary_doc.get("skippedTests"),
        "cases": cases,
    },
    "run_url": env.get("RUN_URL"),
}, indent=2))
