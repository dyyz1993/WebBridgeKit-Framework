"""Exercise the workflow's real retry loop with controlled Xcode commands."""

import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest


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
xcpretty() {
    cat >/dev/null
    if [[ $CASE == missing-xml ]]; then return 0; fi
    if [[ $CASE == stale && -e build/TestResults-CacheTests-attempt-1.xcresult ]]; then
        return 0
    fi
    echo '<testsuite tests="2"/>' >build/test-results-CacheTests.xml
}
xcrun() {
    case "$CASE" in
        missing-summary) return 2 ;;
        empty) echo '{"result":"Passed","passedTests":0,"failedTests":0,"skippedTests":2}' ;;
        failed) echo '{"result":"Failed","passedTests":1,"failedTests":1,"skippedTests":0}' ;;
        *) echo '{"result":"Passed","passedTests":2,"failedTests":0,"skippedTests":0}' ;;
    esac
}
"""


class TestGroupResults(unittest.TestCase):
    def test_group_result(self):
        for case in ("ok", "retry", "exit65", "missing-xml", "stale", "missing-summary", "empty", "failed"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                (Path(tmp) / "tools").symlink_to(ROOT / "tools")
                proc = subprocess.run(
                    ["bash", "-e", "-c", STUB + STEP],
                    cwd=tmp, env=dict(os.environ, CASE=case), text=True, capture_output=True,
                )
                self.assertEqual(proc.returncode == 0, case in ("ok", "retry"), (proc.stdout, proc.stderr))
                if case == "retry":
                    self.assertIn("::warning::CacheTests", proc.stdout)
                if case not in ("ok", "retry"):
                    self.assertIn("::error::Failed schemes", proc.stdout)


if __name__ == "__main__":
    unittest.main()
