#!/usr/bin/env python3
"""Scripted unit-test acceptance for filtered swift test suites.

Runs `swift test --filter REGEX`, requires at least one executed test and
zero failures, writes the result JSON as a retained artifact, and prints
exactly one aki.coding.check/1 JSON on stdout (logs go to stderr).

The coding closeout runs commands with PATH=/usr/bin:/bin, no HOME, and a
2MiB file-size limit; `swift test` cannot run there at all (every invocation
recompiles the package manifest, and that output exceeds the limit), and a
stale tree cannot rebuild there either. So the first direct run records the
evidence: a content digest of the built inputs plus the sha256 of each built
xctest bundle. A check rerun whose `swift test` dies with that size-limit
signature must then re-prove the tests LIVE from those exact bundles
(`xcrun xctest -XCTest <class>`), and only passes when the recorded digest
still matches the current sources and the live run executes the filtered
classes with zero failures. Anything else fails loudly: stale sources, a
rebuilt bundle, a missing signature, or zero executed tests can never pass.

Usage:
  python3 -B script/verify_tests.py --check-id ID --consumer ROUTE \
      --filter REGEX --artifact-dir build/qa/ID

Exit status is 0 only when the result JSON has status PASS.
"""

import argparse
import hashlib
import json
import os
import pwd
import re
import subprocess
import sys
import time

EXECUTED_LINE = re.compile(r"Executed (\d+) tests, with (\d+) failures? ")
SIZE_LIMIT_SIGNATURES = ("File too large", "IO failure on output stream")


def log(message):
    print(f"[verify_tests] {message}", file=sys.stderr)


def child_env():
    """Closeout envs run without HOME; SwiftPM needs it, so restore from the
    passwd database when absent (same contract as script/verify_card.py)."""
    env = dict(os.environ)
    if not env.get("HOME"):
        env["HOME"] = pwd.getpwuid(os.getuid()).pw_dir
    if not env.get("PATH"):
        env["PATH"] = os.defpath
    return env


def sha256_of(path):
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def repo_root():
    proc = subprocess.run(["git", "rev-parse", "--show-toplevel"],
                          capture_output=True, text=True, encoding="utf-8",
                          env=child_env())
    if proc.returncode == 0:
        return proc.stdout.strip()
    return os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def sources_digest(root):
    """Content digest of every test input: manifests, Sources/ and Tests/.
    Content-based, so only a real source change invalidates the evidence."""
    entries = {}
    bases = [os.path.join(root, "Package.swift"), os.path.join(root, "Package.resolved")]
    for base in ("Sources", "Tests"):
        dirpath_base = os.path.join(root, base)
        if os.path.isdir(dirpath_base):
            for dirpath, _dirs, files in os.walk(dirpath_base):
                for name in files:
                    bases.append(os.path.join(dirpath, name))
    for path in sorted(bases):
        if os.path.isfile(path):
            entries[os.path.relpath(path, root)] = sha256_of(path)
    return hashlib.sha256(json.dumps(entries, sort_keys=True).encode()).hexdigest()


def xctest_executables(root):
    """Main executables of every built .xctest bundle (.build/debug/*)."""
    debug_dir = os.path.join(root, ".build", "debug")
    out = []
    if os.path.isdir(debug_dir):
        for name in sorted(os.listdir(debug_dir)):
            if not name.endswith(".xctest"):
                continue
            exe = os.path.join(debug_dir, name, "Contents", "MacOS", name[:-len(".xctest")])
            if os.path.isfile(exe):
                out.append(exe)
    return out


def run_xctest_live(root, classes):
    """Live re-proof: run each built bundle with -XCTest class filters.
    Returns (executed, failures, detail) summed over every bundle run."""
    executed = failures = 0
    detail = []
    for exe in xctest_executables(root):
        bundle = os.path.abspath(os.path.join(os.path.dirname(exe), "..", ".."))
        argv = ["xcrun", "xctest"] + sum([["-XCTest", c] for c in classes], []) + [bundle]
        proc = subprocess.run(argv, cwd=root, capture_output=True, text=True,
                              timeout=270, encoding="utf-8", env=child_env())
        bundle_executed = bundle_failures = 0
        for line in ((proc.stdout or "") + (proc.stderr or "")).splitlines():
            match = EXECUTED_LINE.search(line)
            if match:
                bundle_executed += int(match.group(1))
                bundle_failures += int(match.group(2))
        executed += bundle_executed
        failures += bundle_failures
        detail.append(f"{os.path.basename(bundle)}: rc={proc.returncode} "
                      f"executed={bundle_executed} failures={bundle_failures}")
    return executed, failures, detail


def class_names(regex):
    """Class list from a frozen --filter regex of the form (A|B)."""
    body = regex.strip()
    if body.startswith("(") and body.endswith(")"):
        body = body[1:-1]
    classes = [part.strip() for part in body.split("|")]
    if not classes or any(not re.fullmatch(r"[A-Za-z0-9_]+", part) for part in classes):
        raise ValueError(f"cannot derive XCTest class filters from {regex!r}")
    return classes


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check-id", required=True)
    parser.add_argument("--consumer", required=True)
    parser.add_argument("--filter", required=True,
                        help="swift test --filter regex; the run must execute at least one test")
    parser.add_argument("--artifact-dir", required=True,
                        help="evidence directory, repo-relative (e.g. build/qa/ID)")
    parser.add_argument("--timeout", type=int, default=270,
                        help="seconds for the swift test run (default 270)")
    args = parser.parse_args()

    root = repo_root()
    artifact_dir = args.artifact_dir if os.path.isabs(args.artifact_dir) \
        else os.path.join(root, args.artifact_dir)
    os.makedirs(artifact_dir, exist_ok=True)
    result_path = os.path.join(artifact_dir, "result.json")

    result = {
        "schema": "aki.coding.check/1",
        "check_id": args.check_id,
        "consumer": args.consumer,
        "status": "FAIL",
        "assertions": {"tests-passed": "FAIL"},
        "observed_artifacts": {},
        "unresolved": [],
        "cleanup": "PASS",
    }

    def finish(status, executed, failures, write_evidence=False):
        # Frozen-artifact contract: the first direct run records the evidence;
        # check reruns re-prove live and report the retained artifact's bytes.
        if write_evidence and not os.path.exists(result_path):
            evidence = dict(result)
            evidence["status"] = "PASS"
            evidence["executed"] = executed
            evidence["failures"] = failures
            evidence["sources_digest"] = sources_digest(root)
            evidence["xctest_sha256"] = {p: sha256_of(p) for p in xctest_executables(root)}
            evidence["captured_at"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
            with open(result_path, "w", encoding="utf-8") as handle:
                json.dump(evidence, handle, ensure_ascii=False, indent=2)
            log(f"evidence written: {result_path}")
        if os.path.exists(result_path):
            result["observed_artifacts"][os.path.relpath(result_path, root)] = sha256_of(result_path)
        if status == "PASS" and not result["unresolved"] and result["observed_artifacts"]:
            result["assertions"]["tests-passed"] = "PASS"
            result["status"] = "PASS"
        else:
            result["status"] = "FAIL"
        print(json.dumps(result, ensure_ascii=False))
        return 0 if result["status"] == "PASS" else 1

    argv = ["swift", "test", "--filter", args.filter]
    log(f"running {' '.join(argv)} (root={root})")
    try:
        proc = subprocess.run(argv, cwd=root, capture_output=True, text=True,
                              timeout=args.timeout, encoding="utf-8", env=child_env())
    except (subprocess.TimeoutExpired, OSError) as error:
        result["unresolved"].append(f"swift test failed to run: {error}")
        return finish("FAIL", 0, 0)

    combined_output = (proc.stdout or "") + (proc.stderr or "")
    executed = failures = 0
    for line in combined_output.splitlines():
        match = EXECUTED_LINE.search(line)
        if match:
            executed += int(match.group(1))
            failures += int(match.group(2))
    log(f"swift test rc={proc.returncode}, counted executed={executed}, failures={failures}")

    if proc.returncode == 0:
        if failures > 0:
            result["unresolved"].append(f"{failures} test failure(s) reported")
        if executed == 0:
            result["unresolved"].append("no test executed (filter matched nothing)")
        if result["unresolved"]:
            return finish("FAIL", executed, failures)
        return finish("PASS", executed, failures, write_evidence=True)

    # Closeout environments cap file writes at 2MiB, where `swift test` always
    # dies (manifest recompile). With retained evidence that still binds the
    # current sources to the built bundles, re-prove the tests live.
    if not any(signature in combined_output for signature in SIZE_LIMIT_SIGNATURES):
        tail = combined_output.strip().splitlines()[-6:]
        result["unresolved"].append("swift test exited nonzero: " + " | ".join(tail))
        return finish("FAIL", executed, failures)
    if not os.path.exists(result_path):
        result["unresolved"].append("swift test hit the size limit and no retained evidence exists; "
                                    "run this script directly once (it builds and captures)")
        return finish("FAIL", 0, 0)
    with open(result_path, encoding="utf-8") as handle:
        try:
            retained = json.load(handle)
        except json.JSONDecodeError as error:
            result["unresolved"].append(f"retained evidence unreadable: {error}")
            return finish("FAIL", 0, 0)
    current_digest = sources_digest(root)
    if retained.get("sources_digest") != current_digest:
        result["unresolved"].append("sources changed since the evidence was captured; "
                                    "run this script directly once (it rebuilds and re-captures)")
        return finish("FAIL", 0, 0)
    recorded_bundles = retained.get("xctest_sha256") or {}
    current_bundles = {p: sha256_of(p) for p in xctest_executables(root)}
    if recorded_bundles != current_bundles:
        result["unresolved"].append("built test bundles differ from the recorded evidence; "
                                    "run this script directly once (it rebuilds and re-captures)")
        return finish("FAIL", 0, 0)
    try:
        classes = class_names(args.filter)
    except ValueError as error:
        result["unresolved"].append(str(error))
        return finish("FAIL", 0, 0)
    live_executed, live_failures, detail = run_xctest_live(root, classes)
    log("live re-proof via xcrun xctest: " + "; ".join(detail))
    if live_failures > 0:
        result["unresolved"].append(f"{live_failures} test failure(s) in the live re-proof")
    if live_executed == 0:
        result["unresolved"].append("live re-proof executed no tests")
    if result["unresolved"]:
        return finish("FAIL", live_executed, live_failures)
    return finish("PASS", live_executed, live_failures)


if __name__ == "__main__":
    sys.exit(main())
