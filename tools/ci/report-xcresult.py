"""Fail closed on empty, missing or unsuccessful XCTest summaries."""

import json
import os
import sys
from pathlib import Path

data = json.loads(Path(sys.argv[1]).read_text())
passed, failed, skipped = (data[k + "Tests"] for k in ("passed", "failed", "skipped"))
text = f"{sys.argv[2]} — {passed} passed, {failed} failed, {skipped} skipped"
print(f"::notice::{text}")
for path in [*sys.argv[3:], os.environ.get("GITHUB_STEP_SUMMARY")]:
    if path:
        with open(path, "a") as report:
            print(f"- {text}", file=report)
if failed or not passed or data.get("result") != "Passed":
    sys.exit(1)
