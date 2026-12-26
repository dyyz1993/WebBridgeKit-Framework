#!/bin/bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
derived="${DERIVED_DATA_PATH:-/tmp/wbk-dd}"
workspace=WebBridgeKit.xcworkspace

usage() {
    cat <<'USAGE'
Usage: ./run_tests.sh [smoke|build|test|services]
  smoke, build  Build WebBridgeKit and AppTemplate (default).
  test          Run the SDK unit scheme TEST_SCHEME (default CacheTests).
  services      Explicitly start and verify legacy fixture services.

Set TEST_DESTINATION to select a simulator, or use the first available iPhone.
Use DERIVED_DATA_PATH for build/test output, LOG_PATH for the build log,
and BUILD_ARCH to override the simulator build architecture.
USAGE
}

prepare_workspace() {
    if [[ ! -f WebBridgeKit.xcodeproj/project.pbxproj ]]; then
        xcodegen generate
    fi
    if [[ ! -f "$workspace/contents.xcworkspacedata" ]] ||
        ! cmp -s Podfile.lock Pods/Manifest.lock ||
        ! grep -q 'Pods-WebBridgeKit.*xcconfig' WebBridgeKit.xcodeproj/project.pbxproj; then
        pod install
    fi
}

run_build() {
    local log="${LOG_PATH:-/tmp/wbk-build.log}"
    local scheme status
    : > "$log"
    for scheme in WebBridgeKit AppTemplate; do
        echo "[verify-build] Building $scheme for iOS Simulator (log: $log)"
        xcodebuild build -workspace "$workspace" -scheme "$scheme" \
            -sdk iphonesimulator -arch "${BUILD_ARCH:-$(uname -m)}" \
            -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO >> "$log" 2>&1 || {
            status=$?
            tail -40 "$log"
            echo "BUILD_EXIT_CODE=$status"
            exit "$status"
        }
    done
    echo "BUILD_EXIT_CODE=0"
    echo "WARNINGS=$(grep -c 'warning:' "$log" || true)"
}

run_tests() {
    local destination="${TEST_DESTINATION:-}"
    if [[ -z "$destination" ]]; then
        local simulator_id
        simulator_id=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
print(next((d["udid"] for runtime, group in devices.items() if ".iOS-" in runtime
            for d in group if "iPhone" in d.get("deviceTypeIdentifier", "")), ""))')
        if [[ -z "$simulator_id" ]]; then
            echo "No available iPhone simulator. Set TEST_DESTINATION manually." >&2
            exit 1
        fi
        destination="platform=iOS Simulator,id=$simulator_id"
    fi
    xcodebuild test -workspace "$workspace" -scheme "${TEST_SCHEME:-CacheTests}" \
        -sdk iphonesimulator -destination "$destination" \
        -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO
}

case "${1:-smoke}" in
    smoke|build) prepare_workspace; run_build ;;
    test) prepare_workspace; run_tests ;;
    services)
        bash scripts/services.sh start
        bash scripts/services.sh verify
        ;;
    -h|--help|help) usage ;;
    *) usage >&2; exit 64 ;;
esac
