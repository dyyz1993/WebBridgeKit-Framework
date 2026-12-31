import contextlib
import io
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import install_pods


class TrunkBootstrapTests(unittest.TestCase):
    error = "[!] Unable to add a source with url `https://cdn.cocoapods.org/` named `trunk`."

    def run_install(self, message, second=0, first=1):
        with tempfile.TemporaryDirectory(prefix="pod fixture ") as directory:
            tool = Path(directory, "pod")
            tool.write_text("""#!/bin/sh
set -eu
test "$*" = install && test "$COCOAPODS_DISABLE_STATS" = true || exit 75
echo "$*" >> "$RECORD"
if test "$(wc -l < "$RECORD")" -eq 1; then
    printf '%s\\n' "$MESSAGE" >&2
    exit "$FIRST"
fi
exit "$SECOND"
""")
            tool.chmod(0o755)
            calls = Path(directory, "calls")
            log = io.StringIO()
            with patch.dict(os.environ, PATH=directory + os.pathsep + os.environ["PATH"],
                            RECORD=str(calls), MESSAGE=message, FIRST=str(first), SECOND=str(second)), \
                    patch.object(install_pods.time, "sleep") as delay, \
                    contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
                status = install_pods.install()
            self.assertIn(message, log.getvalue())
            runs = calls.read_text().splitlines()
            self.assertIn(runs, [["install"], ["install", "install"]])
            self.assertEqual(delay.call_count, len(runs) - 1)
            self.assertEqual("::error::" in log.getvalue(), status != 0)
            return status, len(runs)

    def test_success_does_not_repeat(self):
        self.assertEqual(self.run_install("Pod installation complete", first=0), (0, 1))

    def test_initialization_can_recover_once(self):
        for message in (self.error, "\033[31m" + self.error + "\033[0m"):
            with self.subTest(message=message):
                self.assertEqual(self.run_install(message), (0, 2))

    def test_repeated_failure_preserves_exit_status(self):
        self.assertEqual(self.run_install(self.error, second=17), (17, 2))

    def test_other_errors_are_final(self):
        for message in (
            "Could not find compatible versions",
            self.error.replace("trunk", "other"),
            self.error.replace("cdn.cocoapods.org", "other.example"),
            self.error + "\nPermission denied",
            "HTTP 403\n" + self.error,
            "certificate verify failed\n" + self.error,
            "Invalid Podfile",
        ):
            with self.subTest(message=message):
                self.assertEqual(self.run_install(message, first=13), (13, 1))
