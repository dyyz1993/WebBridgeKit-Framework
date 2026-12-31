import contextlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest
import zipfile

driver = runpy.run_path(str(Path(__file__).with_name("verification-report.py")))
SHA = "f" * 40


class ReportTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.path = Path(work.name)
        (self.path / "results.md").write_text(
            f"## Simulator verification for {SHA}\nXcode 26.1 Build version 17B22\niOS SDK 26.1\n"
            "- WebBridgeKit-Debug succeeded\n- AppTemplate-Release failed (exit 65)\n"
            "- CoreTests failed (exit 65)\n- ThemeTests failed (exit 1)\n"
            "- HandlerTests-Part1 succeeded\n"
        )
        (self.path / "CoreTests.json").write_text(json.dumps(dict(
            passedTests=35, failedTests=1, skippedTests=0, result="Failed",
            testFailures=[dict(testName="testFailure()\n::error::"), dict(testName="testFailure()error")]
        )))
        (self.path / "HandlerTests-Part1.json").write_text(json.dumps(dict(
            passedTests=500, failedTests=0, skippedTests=1, result="Passed"
        )))

    def test_archive_matches_directory_and_keeps_missing_results_distinct(self):
        archive = self.path / "archive.zip"
        with zipfile.ZipFile(archive, "w") as z:
            for file in self.path.glob("*"):
                if file != archive:
                    z.write(file, file.name)
            z.writestr("../CoreTests.json", b"")
        data = driver["load"](SHA, archive)
        self.assertEqual(data, driver["load"](SHA, self.path))
        self.assertEqual(data["builds"], {"WebBridgeKit-Debug": True, "AppTemplate-Release": False})
        self.assertEqual(data["tests"]["HandlerTests-Part1"], [500, 0, 1, True])
        self.assertEqual(data["tests"]["CoreTests"], [35, 1, 0, False])
        self.assertIsNone(data["tests"]["ThemeTests"])
        self.assertEqual(data["cases"], {"CoreTests": ["testFailure()error"]})

    def test_wrong_commit_rejected(self):
        with self.assertRaises(ValueError):
            driver["load"]("e" * 40, self.path)

    def test_empty_and_invalid_results_never_become_passes(self):
        (self.path / "CoreTests.json").write_text("")
        (self.path / "ThemeTests.json").write_text('{"passedTests":1}')
        result = driver["load"](SHA, self.path)
        self.assertIsNone(result["tests"]["CoreTests"])
        self.assertIsNone(result["tests"]["ThemeTests"])

    def test_fit_annotation_limit_and_escape_untrusted_text(self):
        data = driver["load"](SHA, self.path)
        data["cases"]["CoreTests"] *= 120
        dest = io.StringIO()
        with contextlib.redirect_stdout(dest):
            driver["publish"](data)
        self.assertEqual(dest.getvalue().count("::notice::"), 10)
        self.assertNotIn("::error::", dest.getvalue())
        self.assertIn("::warning::", dest.getvalue())
