#!/bin/bash
# Check CLI routing on any host. These stubs do not build or run iOS code.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir scripts bin WebBridgeKit.xcodeproj WebBridgeKit.xcworkspace Pods
cp "$root/run_tests.sh" .
cp "$root/scripts/verify-build.sh" scripts/
echo 'Pods-WebBridgeKit.debug.xcconfig' > WebBridgeKit.xcodeproj/project.pbxproj
touch WebBridgeKit.xcworkspace/contents.xcworkspacedata Podfile.lock Pods/Manifest.lock
export PATH="$work/bin:$PATH" LOG_PATH="$work/build.log" DERIVED_DATA_PATH="$work/cache"
unset TEST_SCHEME TEST_DESTINATION FAIL_SCHEME
mkdir cache
touch cache/keep
cat > bin/xcodebuild <<'STUB'
#!/bin/bash
action=$1
while (( $# )); do
    case "$1" in
        -scheme) scheme=$2 ;;
        -destination) destination=$2 ;;
    esac
    shift
done
echo "$action $scheme${destination:+ $destination}" >> calls
if [[ "$scheme" == "${FAIL_SCHEME:-}" ]]; then exit 65; fi
STUB
cat > bin/xcrun <<'STUB'
#!/bin/bash
echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-18-0":[{"udid":"A1","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-16"}]}}'
STUB
printf '#!/bin/bash\nexit 77\n' > bin/pod
chmod +x bin/*
bash run_tests.sh smoke
bash scripts/verify-build.sh
bash run_tests.sh test
TEST_SCHEME=MessageTests TEST_DESTINATION='id=B2' bash run_tests.sh test
test -f cache/keep
diff -u - calls <<'EXPECTED'
build WebBridgeKit
build AppTemplate
build WebBridgeKit
build AppTemplate
test CacheTests platform=iOS Simulator,id=A1
test MessageTests id=B2
EXPECTED
sed -n '/^schemes:/,$p' "$root/project.yml" > schemes
while read -r action scheme rest; do
    grep -qx "  $scheme:" schemes
done < calls
for scheme in WebBridgeKit AppTemplate; do
    status=0
    FAIL_SCHEME="$scheme" bash run_tests.sh build || status=$?
    test "$status" = 65
done
echo "PASS: standalone SDK command routing and error propagation"
