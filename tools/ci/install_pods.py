"""Install the locked dependencies, recovering once from a failed trunk bootstrap."""
import os
import re
import subprocess
import sys
import time


# CocoaPods can fail before dependency resolution on a fresh runner. Do not
# retry resolution, project errors or installs from another spec repository.
TRUNK = re.compile(r"Unable to add a source with url [`'\"]https://cdn\.cocoapods\.org/?[`'\"] named [`'\"]trunk[`'\"]")
PERMANENT = re.compile(
    r"permission denied|operation not permitted|not authorized|unauthorized|forbidden|"
    r"authentication failed|\b(?:401|403)\b|certificate verify failed|could not find compatible versions",
    re.IGNORECASE,
)
ANSI = re.compile(r"\x1b\[[0-9;]*m")


def install():
    for attempt in range(2):
        bootstrap_failed = False
        permanent = False
        with subprocess.Popen(
            ["pod", "install"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors="replace", env=dict(os.environ, COCOAPODS_DISABLE_STATS="true"),
        ) as process:
            for line in process.stdout:
                print(line, end="", flush=True)
                message = ANSI.sub("", line)
                bootstrap_failed |= bool(TRUNK.search(message))
                permanent |= bool(PERMANENT.search(message))
        status = process.returncode
        if status == 0:
            return 0
        if status < 0:
            return 128 - status
        if attempt or permanent or not bootstrap_failed:
            print("::error::CocoaPods installation failed before compilation", file=sys.stderr)
            return status
        print("::warning::CocoaPods trunk initialization failed, retrying once in 5 seconds", flush=True)
        time.sleep(5)


if __name__ == "__main__":
    sys.exit(install())
