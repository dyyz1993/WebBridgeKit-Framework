#!/usr/bin/env python3
"""Summarise an xcpretty JUnit report as "<tests> <failures> <errors>".

CI treats a report with zero tests as a failure: a destination that never
ran a case must not pass on the mere existence of an (empty) report.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path


def total(xml: str, attribute: str) -> int:
    # `<testsuite\b` deliberately does not match the `<testsuites>` root.
    return sum(int(count) for count in re.findall(rf'<testsuite\b[^>]*\b{attribute}="(\d+)"', xml))


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: ci-junit-summary.py <junit.xml>", file=sys.stderr)
        return 2
    path = Path(sys.argv[1])
    if not path.is_file():
        print("0 0 0")
        return 0
    xml = path.read_text(encoding="utf-8", errors="replace")
    print(f"{total(xml, 'tests')} {total(xml, 'failures')} {total(xml, 'errors')}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
