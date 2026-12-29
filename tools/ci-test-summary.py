#!/usr/bin/env python3
"""Count and report what an `xcodebuild test` run really executed.

Xcode 27 no longer prints "Test Case '…'" lines, so xcpretty's JUnit report
comes out empty. Counts come from the xcresult (`xcresulttool get
test-results summary`), else from the unique ✓ / ✗ cases of the raw log
(Swift Testing prints them; XCTest cases do not appear there on Xcode 27),
else from the final "Executed N tests" line. The JUnit report is written
from the xcresult's test tree (`xcresulttool get test-results tests`), with
the ✓ / ✗ lines as the fallback.

  summary <xcodebuild.log> [xcresult]   -> "<tests> <failures> <skipped> <source>"
  junit   <xcodebuild.log> <suite> [xcresult] -> JUnit XML, one <testcase> per case
  junit-total <junit.xml>               -> "<tests> <failures> <errors>"
"""
from __future__ import annotations

import json
import re
import subprocess
import sys
from html import escape
from pathlib import Path

ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
SUMMARY_LINE = re.compile(
    r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures? \(\d+ unexpected\)"
)
PASSED_CASE = re.compile(r"^\s*✓ (\w+) \(([\d.]+) seconds\)\s*$")
FAILED_CASE = re.compile(r"^\s*✗ (\w+), (.*)$")


def log_lines(path: str) -> list[str]:
    file = Path(path)
    if not file.is_file():
        return []
    return [ANSI.sub("", line) for line in file.read_text(encoding="utf-8", errors="replace").splitlines()]


def from_cases(lines: list[str]) -> tuple[int, int, int] | None:
    """Unique ✓ / ✗ case names: every case the run reported, either framework."""
    passed = {match.group(1) for line in lines if (match := PASSED_CASE.match(line))}
    failed = {match.group(1) for line in lines if (match := FAILED_CASE.match(line))}
    if not passed and not failed:
        return None
    return len(passed | failed), len(failed), 0


def from_log(lines: list[str]) -> tuple[int, int, int]:
    """The last "Executed N tests" line: the XCTest total (per-suite lines
    precede it; Swift Testing cases are not included)."""
    tests = failures = skipped = 0
    for line in lines:
        match = SUMMARY_LINE.search(line)
        if match:
            tests, skipped, failures = int(match.group(1)), int(match.group(2) or 0), int(match.group(3))
    return tests, failures, skipped


def xcresult_tool(path: str, kind: str) -> dict | None:
    try:
        result = subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", kind, "--path", path],
            capture_output=True, text=True, timeout=180,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return None


def cases_from_xcresult(path: str | None) -> list[tuple[str, str, str, str | None, bool]] | None:
    """(name, classname, seconds, failure message | None, skipped) per Test Case node."""
    data = xcresult_tool(path, "tests") if path and Path(path).is_dir() else None
    if not data:
        return None
    cases: list[tuple[str, str, str, str | None, bool]] = []

    def visit(node: dict) -> None:
        if node.get("nodeType") == "Test Case":
            identifier = node.get("nodeIdentifier") or node.get("name") or "test"
            classname, _, name = identifier.rpartition("/")
            failure = "; ".join(
                child.get("name", "") for child in node.get("children", [])
                if child.get("nodeType") == "Failure Message"
            ) or None
            result = node.get("result", "")
            if result in ("Failed", "Failure") and not failure:
                failure = "Test failed without a failure message"
            seconds = node.get("durationInSeconds")
            cases.append((name.rstrip("()"), classname or "Tests", f"{seconds:.3f}" if isinstance(seconds, (int, float)) else "0", failure, result == "Skipped"))
            return
        for child in node.get("children", []):
            visit(child)

    for node in data.get("testNodes", []):
        visit(node)
    return cases


def from_xcresult(path: str | None) -> tuple[int, int, int] | None:
    if not path or not Path(path).is_dir():
        return None
    try:
        result = subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", path],
            capture_output=True, text=True, timeout=120,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    try:
        data = json.loads(result.stdout)
    except json.JSONDecodeError:
        return None
    total = data.get("totalTestCount")
    if not isinstance(total, int) or total <= 0:
        return None
    return total, int(data.get("failedTests", 0)), int(data.get("skippedTests", 0))


def junit(lines: list[str], suite: str, xcresult: str | None = None) -> str:
    from_result = cases_from_xcresult(xcresult)
    if from_result is not None:
        failures = sum(1 for case in from_result if case[3] is not None)
        skipped = sum(1 for case in from_result if case[4])
        out = [
            '<?xml version="1.0" encoding="UTF-8"?>',
            f'<testsuite name="{escape(suite)}" tests="{len(from_result)}" failures="{failures}" skipped="{skipped}">',
        ]
        for name, classname, seconds, failure, was_skipped in from_result:
            if was_skipped:
                out.append(
                    f'<testcase name="{escape(name)}" classname="{escape(classname)}" time="{seconds}">'
                    '<skipped/></testcase>'
                )
            elif failure is None:
                out.append(f'<testcase name="{escape(name)}" classname="{escape(classname)}" time="{seconds}"/>')
            else:
                out.append(
                    f'<testcase name="{escape(name)}" classname="{escape(classname)}" time="{seconds}">'
                    f'<failure message="{escape(failure)}"/></testcase>'
                )
        out.append("</testsuite>")
        return "\n".join(out) + "\n"
    cases: dict[str, list[str | None]] = {}
    for line in lines:
        passed = PASSED_CASE.match(line)
        if passed:
            cases.setdefault(passed.group(1), [passed.group(2), None])
            continue
        failed = FAILED_CASE.match(line)
        if failed:
            name, message = failed.group(1), failed.group(2).strip()
            entry = cases.setdefault(name, ["0", None])
            entry[1] = message if entry[1] is None else f"{entry[1]}; {message}"
    if not cases:
        counted = from_xcresult(xcresult)
        if counted is None:
            counted = from_log(lines)
        tests, failures, skipped = counted
        return (
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            f'<testsuite name="{escape(suite)}" tests="{tests}" failures="{failures}" skipped="{skipped}"/>\n'
        )
    failures = sum(1 for _, failure in cases.values() if failure is not None)
    out = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        f'<testsuite name="{escape(suite)}" tests="{len(cases)}" failures="{failures}">',
    ]
    for name, (seconds, failure) in cases.items():
        if failure is None:
            out.append(f'<testcase name="{escape(name)}" classname="{escape(suite)}" time="{seconds}"/>')
        else:
            out.append(
                f'<testcase name="{escape(name)}" classname="{escape(suite)}">'
                f'<failure message="{escape(failure)}"/></testcase>'
            )
    out.append("</testsuite>")
    return "\n".join(out) + "\n"


def junit_total(path: str) -> tuple[int, int, int]:
    file = Path(path)
    xml = file.read_text(encoding="utf-8", errors="replace") if file.is_file() else ""

    def total(attribute: str) -> int:
        # `<testsuite\b` deliberately does not match the `<testsuites>` root.
        return sum(int(count) for count in re.findall(rf'<testsuite\b[^>]*\b{attribute}="(\d+)"', xml))

    return total("tests"), total("failures"), total("errors")


def main(argv: list[str]) -> int:
    if len(argv) in (3, 4) and argv[1] == "summary":
        counted = from_xcresult(argv[3]) if len(argv) == 4 else None
        source = "xcresult"
        if counted is None:
            lines = log_lines(argv[2])
            counted = from_cases(lines)
            source = "cases"
        if counted is None:
            counted = from_log(log_lines(argv[2]))
            source = "executed-line"
        tests, failures, skipped = counted
        print(f"{tests} {failures} {skipped} {source}")
        return 0
    if len(argv) in (4, 5) and argv[1] == "junit":
        suite = argv[3]
        try:
            sys.stdout.write(junit(log_lines(argv[2]), suite, argv[4] if len(argv) == 5 else None))
        except Exception as error:  # a report must never be what fails the job
            print(f"::warning::ci-test-summary junit failed: {error}", file=sys.stderr)
            sys.stdout.write(f'<?xml version="1.0" encoding="UTF-8"?>\n<testsuite name="{escape(suite)}" tests="0" failures="0"/>\n')
        return 0
    if len(argv) == 3 and argv[1] == "junit-total":
        print("%d %d %d" % junit_total(argv[2]))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
