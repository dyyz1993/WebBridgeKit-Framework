"""Require actual executed cases, even when a reporter claims a nonzero total."""

import sys
from xml.etree import ElementTree


tree = ElementTree.parse(sys.argv[1])
cases = tree.findall(".//testcase")
if tree.findall(".//failure") or tree.findall(".//error"):
    sys.exit("JUnit records failed tests")
if not any(case.find("skipped") is None for case in cases):
    sys.exit("No executed cases in the JUnit report")
