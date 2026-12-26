"""Exercise the workflow's real retry loop with controlled Xcode commands."""

import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest
from xml.etree import ElementTree


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = (ROOT / ".github/workflows/ci.yml").read_text()
BLOCK = WORKFLOW.split("- name: Run All Schemes in Group", 1)[1]
STEP = textwrap.dedent(BLOCK.split("run: |\n", 1)[1].split("\n      - name:", 1)[0])
STEP = STEP.replace("${{ matrix.group.schemes }}", "CacheTests")
STEP = STEP.replace("${{ matrix.group.name }}", "CoreA")
STEP = STEP.replace("${{ steps.sim.outputs.device_id }}", "test-device")
STUB = r"""
sleep() { :; }
xcodebuild() {
    mkdir build/TestResults-CacheTests.xcresult || return 5
    echo "sample output"
    if [[ $CASE == exit65 ]]; then return 65; fi
    if [[ $CASE == retry || $CASE == stale ]]; then
        [[ -e build/TestResults-CacheTests-attempt-1.xcresult ]] || return 65
    fi
}
xcpretty() { cat >/dev/null; }
xcrun() {
    case "$CASE" in
        missing-summary) return 2 ;;
        empty) echo '{"result":"Passed","passedTests":0,"failedTests":0,"skippedTests":2}' ;;
        failed) echo '{"result":"Failed","passedTests":1,"failedTests":1,"skippedTests":0}' ;;
        *) echo '{"result":"Passed","passedTests":1,"failedTests":0,"skippedTests":1}' ;;
    esac
}
"""


# ci-test-summary.py invokes xcrun in a child process. The tree is a
# separate data source from the summary used by report-xcresult.py.
TREE = r"""#!/bin/bash
if [[ $4 != tests ]]; then exit 2; fi
case "$CASE" in
    missing-tree) exit 2 ;;
    no-cases) echo '{"testNodes":[]}' ;;
    all-skipped) echo '{"testNodes":[{"nodeType":"Test Case","name":"a","result":"Skipped"}]}' ;;
    failed-tree) echo '{"testNodes":[{"nodeType":"Test Case","name":"a","result":"Failed"}]}' ;;
    stale)
        if [[ -e build/TestResults-CacheTests-attempt-1.xcresult ]]; then
            echo '{"testNodes":[]}'
        else
            echo '{"testNodes":[{"nodeType":"Test Case","name":"a","result":"Passed"}]}'
        fi ;;
    *) echo '{"testNodes":[{"children":[{"nodeType":"Test Case","nodeIdentifier":"A/testA()","result":"Passed"},{"nodeType":"Test Case","nodeIdentifier":"B/testB()","result":"Skipped"}]}]}' ;;
esac
"""


class TestGroupResults(unittest.TestCase):
    def test_group_result(self):
        for case in (
            "ok", "retry", "exit65", "missing-tree", "no-cases", "all-skipped",
            "failed-tree", "stale", "missing-summary", "empty", "failed",
        ):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                (Path(tmp) / "tools").symlink_to(ROOT / "tools")
                tool = Path(tmp) / "xcrun"
                tool.write_text(TREE)
                tool.chmod(0o755)
                env = dict(os.environ, CASE=case, PATH=tmp + os.pathsep + os.environ["PATH"])
                proc = subprocess.run(
                    ["bash", "-e", "-c", STUB + STEP],
                    cwd=tmp, env=env, text=True, capture_output=True,
                )
                self.assertEqual(proc.returncode == 0, case in ("ok", "retry"), (proc.stdout, proc.stderr))
                if case in ("ok", "retry"):
                    suite = ElementTree.parse(Path(tmp) / "build/test-results-CacheTests.xml")
                    self.assertEqual(len(suite.findall(".//testcase")), 2)
                    self.assertEqual(len(suite.findall(".//skipped")), 1)
                if case == "retry":
                    self.assertIn("::warning::CacheTests", proc.stdout)
                if case not in ("ok", "retry"):
                    self.assertIn("::error::Failed schemes", proc.stdout)


if __name__ == "__main__":
    unittest.main()
