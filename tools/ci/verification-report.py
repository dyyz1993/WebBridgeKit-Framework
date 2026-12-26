"""Read verification metadata without extracting bundles or running candidate code."""

import json
from pathlib import Path
import re
import sys
import zipfile


def collect(sha, read):
    report = read("results.md").decode().splitlines()
    if not report or report[0] != f"## Simulator verification for {sha}":
        raise ValueError("Report belongs to a different revision")
    tool = ", ".join(line.strip() for line in report[1:3])
    if not re.fullmatch(r"Xcode [A-Za-z0-9 .,()-]+, iOS SDK [0-9.]+", tool):
        tool = "unknown toolchain"
    data = {"sha": sha, "tool": tool, "builds": {}, "tests": {}, "cases": {}}
    for line in report:
        step = re.fullmatch(r"- ([a-zA-Z0-9_-]+) (succeeded|failed \(exit \d+\))", line)
        if not step:
            continue
        name, result = step.groups()
        ok = result == "succeeded"
        if "Tests" not in name:
            data["builds"][name] = ok
            continue
        try:
            summary = json.loads(read(name + ".json"))
            counts = [summary[key + "Tests"] for key in ("passed", "failed", "skipped")]
            if not all(type(n) is int and n >= 0 for n in counts):
                raise ValueError("Invalid count")
        except (FileNotFoundError, KeyError, ValueError, TypeError):
            data["tests"][name] = None
            continue
        data["tests"][name] = counts + [ok and summary.get("result") == "Passed"]
        names = []
        for item in summary.get("testFailures") or []:
            raw = item.get("testIdentifierString") or item.get("testName") or ""
            case = re.sub(r"[^A-Za-z0-9_./ ()-]", "", raw)[:180]
            if case and case not in names:
                names.append(case)
        if names:
            data["cases"][name] = names
    return data


def load(sha, path):
    if path.is_dir():
        def local(name):
            file = path / name
            if file.is_symlink() or file.stat().st_size > 2_000_000:
                raise ValueError("Invalid metadata file")
            return file.read_bytes()
        return collect(sha, local)
    with zipfile.ZipFile(path) as archive:
        def read(name):
            if archive.getinfo(name).file_size > 2_000_000:
                raise ValueError("Oversized metadata file")
            return archive.read(name)
        return collect(sha, read)


def publish(data):
    # GitHub caps annotations per step. Retain every count even on a failing run.
    cases = data.pop("cases")
    print("::notice::Verification " + json.dumps(data, separators=(",", ":")))
    groups = [(name, case) for name in cases for case in cases[name]]
    for index in range(0, min(len(groups), 90), 10):
        print("::notice::Failed cases " + json.dumps(groups[index:index + 10]))
    if len(groups) > 90:
        print("::warning::Additional test names are in the result bundles.")


if __name__ == "__main__":
    publish(load(sys.argv[1], Path(sys.argv[2])))
