#!/usr/bin/env python3
"""Minimal deterministic structural checks for rules the Swift compiler cannot enforce."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]


def iter_swift_lines_with_debug_state(path: Path):
    debug_stack: list[bool] = []
    for lineno, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        stripped = line.strip()
        if re.match(r"^#if\b", stripped):
            debug_stack.append("DEBUG" in stripped)
        elif re.match(r"^#elseif\b", stripped):
            if debug_stack:
                debug_stack[-1] = "DEBUG" in stripped
        elif re.match(r"^#else\b", stripped):
            if debug_stack:
                debug_stack[-1] = not debug_stack[-1]
        elif re.match(r"^#endif\b", stripped):
            if debug_stack:
                debug_stack.pop()
        yield lineno, line, any(debug_stack)


def check_privacy_logs(root: Path) -> list[dict]:
    findings = []
    sensitive_public = re.compile(
        r"\\\(\s*[^)]*(?:localizedDescription|plainText(?!\.count)|note(?!\.count)|query(?!\.count)|bundleID|filePath|storageRef(?!s?\.count))[^)]*,\s*privacy:\s*\.public\s*\)"
    )
    raw_print = re.compile(r"^\s*(?:Swift\.)?(?:print|NSLog)\s*\(")
    for base in ("Scopy", "ScopyUISupport"):
        for path in sorted((root / base).rglob("*.swift")):
            rel = str(path.relative_to(root))
            for lineno, line, in_debug in iter_swift_lines_with_debug_state(path):
                stripped = line.strip()
                if stripped.startswith("//"):
                    continue
                if sensitive_public.search(line):
                    findings.append({"rule": "privacy-logs", "path": f"{rel}:{lineno}", "detail": stripped})
                if not in_debug and raw_print.search(line):
                    findings.append({"rule": "no-prod-print", "path": f"{rel}:{lineno}", "detail": stripped})
    return findings


def check_fortesting_outside_debug(root: Path) -> list[dict]:
    findings = []
    decl_re = re.compile(r"\b(?:func|var|let|struct|class|enum|static)\b[^/\n]*ForTesting\b")
    for base in ("Scopy", "ScopyUISupport"):
        for path in sorted((root / base).rglob("*.swift")):
            rel = str(path.relative_to(root))
            for lineno, line, in_debug in iter_swift_lines_with_debug_state(path):
                stripped = line.strip()
                if stripped.startswith("//"):
                    continue
                if not in_debug and decl_re.search(line):
                    findings.append({"rule": "fortesting-outside-debug", "path": f"{rel}:{lineno}", "detail": stripped})
    return findings


def check_module_partition(root: Path) -> list[dict]:
    findings = []
    pkg_text = (root / "Package.swift").read_text(encoding="utf-8")
    proj_text = (root / "project.yml").read_text(encoding="utf-8")

    # Verify backend dirs are excluded from app target and NOT excluded from ScopyKit.
    backend_dirs = ["Application", "Domain", "Extensions", "Infrastructure", "Services", "Utilities"]
    app_dirs = ["Design", "Localization", "Observables", "Presentation", "Views"]

    pkg_block = re.search(r'name:\s*"ScopyKit".*?exclude:\s*\[(.*?)\]', pkg_text, re.S)
    proj_block = re.search(r"targets:\s*\n\s+Scopy:\s*\n.*?excludes:\s*\n((?:\s+-\s+.*\n|\s+#.*\n)+)", proj_text, re.S)
    if not pkg_block or not proj_block:
        return [{"rule": "module-partition", "path": "Package.swift", "detail": "Unable to locate ScopyKit/Scopy excludes"}]

    pkg_excludes = set(re.findall(r'"([^"]+)"', pkg_block.group(1)))
    proj_excludes = set(re.findall(r'-\s+"([^"]+)"', proj_block.group(1)))

    for d in backend_dirs:
        if d in pkg_excludes:
            findings.append({"rule": "module-partition", "path": "Package.swift", "detail": f"Backend dir {d} excluded from ScopyKit"})
        if f"{d}/**" not in proj_excludes:
            findings.append({"rule": "module-partition", "path": "project.yml", "detail": f"Backend dir {d}/** missing from Scopy excludes"})
    for d in app_dirs:
        if d not in pkg_excludes:
            findings.append({"rule": "module-partition", "path": "Package.swift", "detail": f"App dir {d} missing from ScopyKit excludes"})
        if f"{d}/**" in proj_excludes:
            findings.append({"rule": "module-partition", "path": "project.yml", "detail": f"App dir {d}/** excluded from Scopy target"})
    return findings


def check_orphan_env_hooks(root: Path) -> list[dict]:
    env_re = re.compile(r'"(SCOPY_[A-Z0-9_]+)"')
    read_keys: dict[str, str] = {}
    for base in ("Scopy", "ScopyUISupport"):
        for path in sorted((root / base).rglob("*.swift")):
            rel = str(path.relative_to(root))
            for lineno, line, _ in iter_swift_lines_with_debug_state(path):
                if line.strip().startswith("//"):
                    continue
                for key in env_re.findall(line):
                    if key.startswith("SCOPY_EXPORT_PDF_"):
                        continue
                    read_keys.setdefault(key, f"{rel}:{lineno}")

    consumer_corpus = []
    for search_dir in ("scripts", "ScopyTests", "Tools", "doc/current", ".github"):
        p = root / search_dir
        if not p.exists():
            continue
        for f in p.rglob("*"):
            if f.is_file() and f.suffix in (".swift", ".py", ".sh", ".md", ".yml", ".yaml", ".js"):
                consumer_corpus.append(f.read_text(encoding="utf-8", errors="replace"))
    makefile = root / "Makefile"
    if makefile.is_file():
        consumer_corpus.append(makefile.read_text(encoding="utf-8", errors="replace"))
    joined = "\n".join(consumer_corpus)

    findings = []
    for key, loc in sorted(read_keys.items()):
        if key not in joined:
            findings.append({"rule": "orphan-env-hook", "path": loc, "detail": f"No script/test/doc consumer sets {key}"})
    return findings


def check_test_pasteboard(root: Path) -> list[dict]:
    """Service constructors already require a destination. Catch explicit shared destinations."""
    shared = re.compile(
        r"\bNSPasteboard\s*\.\s*(?:general|withUniqueName)\b|"
        r"\b(?:pasteboard|to|NSPasteboard)\s*[:=]\s*\.general\b|"
        r'\bmonitorPasteboardName\s*:\s*(?:nil\b|"")'
    )
    return [
        {"rule": "test-pasteboard", "path": f"{path.relative_to(root)}:{number}",
         "detail": "Use RealStack.pasteboard or makeTestPasteboard() in native tests"}
        for path in sorted((root / "ScopyTests").rglob("*.swift"))
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
        if shared.search(line.split("//", 1)[0])
    ]


def native_cases(root: Path):
    """Read the XCTest source inventory independently of Xcode's generated project."""
    method = re.compile(r"^([ \t]*)(?:override\s+)?func\s+(test\w*)\s*\(\s*\)")
    for path in sorted((root / "ScopyTests").rglob("*.swift")):
        lines = path.read_text(encoding="utf-8").splitlines()
        suite = None
        for index, line in enumerate(lines):
            if declaration := re.match(r"^\s*(?:final\s+)?class (\w+)\s*:\s*XCTestCase\b", line):
                suite = declaration[1]
            match = method.match(line)
            if not match:
                continue
            # A brace inside HTML or LaTeX must not hide the next test.
            indent, name = match.groups()
            body = [line.split("//", 1)[0]]
            for j in range(index + 1, len(lines)):
                code = lines[j].split("//", 1)[0].rstrip()
                if code.startswith(indent + "}") or method.match(code):
                    break
                body.append(code.removeprefix(indent))
            yield path.relative_to(root), index + 1, suite, name, body


def check_zero_assertion_tests(root: Path) -> list[dict]:
    silent_guard = re.compile(r"    guard\b.+\belse\s*{\s*return\s*}")
    assertion = re.compile(r"\b(?:XCTAssert\w*|XCTFail|assert[A-Z]\w*|expectError)\s*\(")
    findings = []
    for path, start, _, name, body in native_cases(root):
        for number, line in enumerate(body, start):
            if silent_guard.match(line):
                findings.append({
                    "rule": "silent-test-return",
                    "path": f"{path}:{number}",
                    "detail": f"{name}: use try XCTUnwrap for required fixtures or XCTFail on failure",
                })
        if not assertion.search("\n".join(body)):
            findings.append({
                "rule": "zero-assertion-test",
                "path": f"{path}:{start}",
                "detail": f"{name}: verify the outcome with XCTAssert or an assert helper, or remove the test",
            })
    return findings


ALL_RULES = {
    "privacy-logs": check_privacy_logs,
    "fortesting-outside-debug": check_fortesting_outside_debug,
    "module-partition": check_module_partition,
    "orphan-env-hooks": check_orphan_env_hooks,
    "test-pasteboard": check_test_pasteboard,
    "zero-assertion-tests": check_zero_assertion_tests,
}


def run_lint(root: Path, rules: list[str] | None = None) -> dict:
    selected = rules or list(ALL_RULES)
    findings = []
    for name in selected:
        findings.extend(ALL_RULES[name](root))
    return {"status": "passed" if not findings else "failed", "count": len(findings), "findings": findings}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--rule", action="append", choices=list(ALL_RULES))
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--advisory", action="store_true", help="Report findings without failing exit code")
    args = parser.parse_args()
    report = run_lint(args.root.resolve(), args.rule)
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        for item in report["findings"]:
            print(f"[{item['rule']}] {item['path']}: {item['detail']}")
        print(f"Structure lint: {report['status']} ({report['count']} findings)")
    if report["count"] > 0 and not args.advisory:
        sys.exit(1)


if __name__ == "__main__":
    main()
