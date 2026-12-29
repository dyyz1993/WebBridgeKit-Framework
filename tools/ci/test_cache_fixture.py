import subprocess
import sys
import unittest
from pathlib import Path

DRIVER = Path(__file__).with_name("with-cache-fixture.py")
CHECK = """
import json
from urllib.error import HTTPError
from urllib.request import urlopen

root = "http://127.0.0.1:8081"
base = root + "/test_resources/cases/persistent_with_id/"
manifest = json.load(urlopen(base + "manifest.json", timeout=3))
assert manifest["persistent"] is True
assert manifest["appid"] == "com.test.persistent"
assert manifest["name"] == "持久化测试 (有 AppID)"
assert len(manifest["resources"]) == 2
html = urlopen(base, timeout=3).read()
assert html.startswith(b"<!doctype html>")
for name, path in manifest["resources"].items():
    assert name.encode() in html and urlopen(base + path, timeout=3).read()
try:
    urlopen(root + "/README.md", timeout=3)
except HTTPError as error:
    assert error.code == 404
else:
    raise AssertionError("Unrelated paths must stay private")
"""


class CacheFixtureTests(unittest.TestCase):
    def test_content_and_exit_codes(self):
        for expected in (0, 65):
            cmd = [sys.executable, str(DRIVER), sys.executable, "-c", CHECK + f"raise SystemExit({expected})"]
            self.assertEqual(subprocess.run(cmd).returncode, expected)


if __name__ == "__main__":
    unittest.main()
