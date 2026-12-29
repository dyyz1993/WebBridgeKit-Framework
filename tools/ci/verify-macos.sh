#!/usr/bin/env bash
# Run from the checkout under test. The driver can live in a separate checkout.
set -euo pipefail
export COCOAPODS_DISABLE_STATS=true
sha=$(git rev-parse HEAD)
[[ "$sha" == "${EXPECTED_SHA:-$sha}" ]] || { echo 'Unexpected source revision' >&2; exit 1; }
out="$PWD/build/verification"
mkdir -p "$out"
report="$out/results.md"
if [[ -e "$report" ]]; then
    echo 'Use a fresh checkout to avoid mixing results from different runs.' >&2
    exit 1
fi

report_line() {
    printf '%s\n' "$*" | tee -a "$report"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"; fi
}

report_line "## Simulator verification for $sha"
report_line "$(xcodebuild -version | paste -sd ' ' -)"
report_line "iOS SDK $(xcrun --sdk iphonesimulator --show-sdk-version)"
xcodegen generate
pod install
workspace=WebBridgeKit.xcworkspace

# The same destination and DerivedData are reused within one revision only.
failures=0
run_xcode() {
    local name=$1
    shift
    local bundle="$out/$name.xcresult" log="$out/$name.log" status=0
    echo "::group::$name"
    local -a command=(xcodebuild)
    if [[ "$name" == HandlerTests-Part1 ]]; then
        command=(python3 "$(dirname "${BASH_SOURCE[0]}")/with-cache-fixture.py" xcodebuild)
    fi
    "${command[@]}" -quiet "$@" -workspace "$workspace" -sdk iphonesimulator \
        -derivedDataPath "$PWD/build/DerivedData" -resultBundlePath "$bundle" \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO > "$log" 2>&1 || status=$?
    echo "::endgroup::"
    if [[ $status != 0 ]]; then
        # Diagnostics stay visible via the check API even if artifact storage is full.
        grep -E 'error:|Test Case .* failed|Testing failed|^xcodebuild:' "$log" | head -n 6 | \
            sed 's/%/%25/g; s/^/::error::/' || true
        tail -n 20 "$log"
    fi
    if [[ $1 == test ]]; then
        if ! xcrun xcresulttool get test-results summary --path "$bundle" > "$out/$name.json" ||
           ! python3 "$(dirname "${BASH_SOURCE[0]}")/report-xcresult.py" "$out/$name.json" "$name" "$report"
        then
            status=1
        fi
    fi
    if [[ $status != 0 ]]; then
        report_line "- $name failed (exit $status)"
        echo "::error::$name failed. See the build log and result bundle."
        failures=$((failures+1))
    else
        echo "::notice::$name succeeded"
        report_line "- $name succeeded"
    fi
}

for cfg in Debug Release; do
    for target in WebBridgeKit AppTemplate; do
        run_xcode "$target-$cfg" build -scheme "$target" -configuration "$cfg" \
            -destination 'generic/platform=iOS Simulator'
    done
done

# Create a disposable device compatible with an installed runtime. Never erase
# or change a developer's existing simulator, including on a local Mac.
udid=$(python3 "$(dirname "${BASH_SOURCE[0]}")/create-simulator.py")
[[ "$udid" =~ ^[A-Fa-f0-9-]{36}$ ]] || { echo 'Could not create simulator' >&2; exit 1; }
cleanup() {
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" || true
}
trap cleanup EXIT
python3 - "$udid" <<'PY'
import subprocess, sys
subprocess.run(["xcrun", "simctl", "bootstatus", sys.argv[1], "-b"], timeout=300, check=True)
PY
destination="platform=iOS Simulator,id=$udid"
for scheme in CoreTests ServicesTests HandlerTests-Part1 CacheTests ModelsTests ViewModelTests \
    BridgeTests MessageTests HandlerTests-Part2 UtilsTests CommandParserTests WebSocketTests \
    SkillsTests AITests InfrastructureTests BaseTests ExtensionsTests ManagersTests ThemeTests WebBridgeKitTests; do
    run_xcode "$scheme" test -scheme "$scheme" -configuration Debug \
        -destination "$destination" -parallel-testing-enabled NO
done
if [[ $failures != 0 ]]; then
    echo "$failures Xcode invocation(s) failed." >&2
    exit 1
fi
