"""Create a fresh iPhone simulator from a compatible installed model and runtime."""

import json
import os
import subprocess
import sys


def simctl(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True, timeout=180).strip()


devices = json.loads(simctl("list", "devices", "available", "-j"))["devices"]
options = []
for runtime, items in devices.items():
    if ".iOS-" not in runtime:
        continue
    version = tuple(int(part) for part in runtime.split(".iOS-")[-1].split("-"))
    for item in items:
        model = item.get("deviceTypeIdentifier", "")
        if ".iPhone-" in model and item.get("isAvailable"):
            options.append((version, runtime, model))
if not options:
    sys.exit("No installed iPhone simulator runtime. Tests cannot run.")
_, runtime, model = max(options)
print(f"Testing on {runtime} {model}", file=sys.stderr)
print(simctl("create", f"PR-check-{os.getpid()}", model, runtime))
