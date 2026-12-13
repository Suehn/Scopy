#!/usr/bin/env python3
"""Check the actual XCTest results, including when a selector silently matched nothing."""
import collections
import json
from pathlib import Path
import re
import subprocess
import sys

from lint.structure import native_cases


def results(nodes):
    for node in nodes:
        if node["nodeType"] == "Test Case":
            yield node
        else:
            yield from results(node.get("children", []))


def main(log, target, *quick_suites):
    if target not in {"test-quick", "test-unit"} or not quick_suites:
        sys.exit("Run make test-quick or make test-unit with a non-empty QUICK_SUITES list.")
    selected = quick_suites if target == "test-quick" else ()
    # Parallel XCTest output interleaves stdout and stderr, even mid-case.
    # Only the structured result contains the reliable per-test verdicts.
    paths = re.findall(r"^\s*(/[^\n]+\.xcresult)\s*$", Path(log).read_text(errors="replace"), re.M)
    if not paths:
        sys.exit("No XCTest result bundle reported. Check the ScopyTestHost launch in " + log)
    data = json.loads(subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "tests", "--path", paths[-1]
    ]))
    inventory = [(suite, name) for _, _, suite, name, _ in native_cases(Path("."))]
    missing = set(quick_suites).difference(suite for suite, _ in inventory)
    if missing:
        sys.exit(f"Unknown native suites: {sorted(missing)}. Update test-quick in Makefile.")
    expected = collections.Counter(
        f"{suite}/{name}()" for suite, name in inventory if not selected or suite in selected
    )
    passed = collections.Counter()
    problems = []
    for case in results(data["testNodes"]):
        name = case["nodeIdentifier"]
        if case["result"] != "Passed":
            problems.append(f"{case['result']}: {name}")
        else:
            passed[name] += 1
    if not expected:
        sys.exit(f"No native test declarations found for {selected or 'ScopyTests'}")
    for label, cases in (("Missing", expected - passed), ("Unexpected", passed - expected)):
        problems.extend(f"{label}: {name}" for name in cases)
    if problems:
        sys.exit("\n".join(problems[:20] + ["Check the test selection and regenerate Scopy.xcodeproj with make setup."]))
    scope = f"{len(selected)} selected suites" if selected else "all suites"
    print(f"Verified {sum(passed.values())} native tests in {scope}. Every requested case passed once.")


if __name__ == "__main__":
    main(*sys.argv[1:])
