#!/bin/bash
set -euo pipefail
if [[ "$(uname -s)" != Darwin || "${GITHUB_ACTIONS:-}" != true ]]; then
  printf '%s\n' 'Этот прогон разрешён только на изолированном Mac в CI.' >&2
  exit 3
fi
work=${1:?new output directory required}
export MESHGRAM_UI_WORK="$work"
export MESHGRAM_UI_ARCH="$(uname -m)"
case "$MESHGRAM_UI_ARCH" in x86_64|arm64) ;; *) exit 3 ;; esac
python3 - <<'PY'
import os
from pathlib import Path
root = Path(os.environ['RUNNER_TEMP']).resolve()
work = Path(os.environ['MESHGRAM_UI_WORK']).resolve()
assert work != root and work.is_relative_to(root) and not work.exists()
assert os.statvfs(root).f_bavail * os.statvfs(root).f_frsize >= 6 * 1024**3
work.mkdir()
(work / 'artifacts').mkdir()
PY
xcrun simctl list runtimes --json > "$work/runtimes.json"
xcrun simctl list devicetypes --json > "$work/types.json"
export MESHGRAM_UI_SDK="$(xcrun --sdk iphonesimulator --show-sdk-version)"
python3 - <<'PY'
import json, os, re
from pathlib import Path
work = Path(os.environ['MESHGRAM_UI_WORK'])
def version(value):
    assert re.fullmatch(r'\d+(\.\d+){0,2}', value)
    return tuple((list(map(int, value.split('.'))) + [0, 0])[:3])
sdk = version(os.environ['MESHGRAM_UI_SDK'])
available = [r for r in json.loads((work/'runtimes.json').read_text())['runtimes']
             if r.get('isAvailable') and '.iOS-' in r['identifier'] and (16, 0, 0) <= version(r['version']) <= sdk]
assert available, 'No installed supported iOS runtime; no downloads or skip-as-pass'
runtime = max(available, key=lambda r: version(r['version']))
types = json.loads((work/'types.json').read_text())['devicetypes']
device_type = next(t['identifier'] for t in types if t['identifier'] == 'com.apple.CoreSimulator.SimDeviceType.iPhone-12')
(work/'runtime-id.txt').write_text(runtime['identifier'])
(work/'type-id.txt').write_text(device_type)
(work/'selection.json').write_text(json.dumps({'runtime':runtime['identifier'], 'version':runtime['version'], 'sdk':os.environ['MESHGRAM_UI_SDK'], 'deviceType':device_type, 'architecture':os.environ['MESHGRAM_UI_ARCH']}))
PY
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# Compile before boot so a cold simulator does not compete with the compiler.
xcodebuild -project "$root/MeshGram.xcodeproj" -scheme MeshGramUI \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/DerivedData" \
  ARCHS="$MESHGRAM_UI_ARCH" ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=YES \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) MESHGRAM_UI_TESTS' \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
  build-for-testing 2>&1 | tee "$work/ui-build.log"
app="$work/DerivedData/Build/Products/Debug-iphonesimulator/MeshGram.app"
codesign --verify --strict "$app"
codesign -dv --verbose=2 "$app" 2> "$work/simulator-signature.log"
grep -qx 'Signature=adhoc' "$work/simulator-signature.log"
valid_device() {
  [[ "$1" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]
}
discard() {
  local device=$1
  xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
  xcrun simctl delete "$device" >/dev/null 2>&1 || true
}
# Finish first-boot setup once. Never install or launch MeshGram on the seed.
seed=$(xcrun simctl create "MeshGram-UI-${GITHUB_RUN_ID:?}-seed" "$(cat "$work/type-id.txt")" "$(cat "$work/runtime-id.txt")")
valid_device "$seed"
trap 'discard "$seed"' EXIT
xcrun simctl bootstatus "$seed" -b
xcrun simctl shutdown "$seed"

# Every method receives its own empty keychain and app container.
run_case() (
  method=$1
  case_dir="$work/$method"
  mkdir "$case_dir"
  device=$(xcrun simctl clone "$seed" "MeshGram-UI-$GITHUB_RUN_ID-$method")
  valid_device "$device"
  [[ "$device" != "$seed" ]]
  trap 'discard "$device"' EXIT
  mkdir "$work/used-$device"
  xcrun simctl boot "$device"
  xcrun simctl bootstatus "$device" -b
  test_status=0
  if xcodebuild -project "$root/MeshGram.xcodeproj" -scheme MeshGramUI \
    -destination "platform=iOS Simulator,id=$device" -destination-timeout 60 \
    -derivedDataPath "$work/DerivedData" -resultBundlePath "$case_dir/results.xcresult" \
    -only-testing:"MeshGramUITests/FriendshipUITests/$method" \
    -parallel-testing-enabled NO ARCHS="$MESHGRAM_UI_ARCH" ONLY_ACTIVE_ARCH=YES \
    -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300 \
    -default-test-execution-time-allowance 300 \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
    test-without-building 2>&1 | tee "$case_dir/ui-test.log"; then
    test_status=0
  else
    codes=("${PIPESTATUS[@]}")
    test_status=${codes[0]}
    if [[ "$test_status" == 0 ]]; then test_status=${codes[1]}; fi
  fi
  export_status=0
  if [[ -d "$case_dir/results.xcresult" ]]; then
    xcrun xcresulttool export attachments --path "$case_dir/results.xcresult" --output-path "$case_dir/raw-attachments" || export_status=$?
  else
    export_status=1
  fi
  # Preserve failed results too; the final report must validate every run.
  printf '%s %s\n' "$test_status" "$export_status" > "$case_dir/status.txt"
)

run_case testRussianInvitationLifecycleOnFreshSimulator
run_case testRussianSetupCancelAndPersistenceOnFreshSimulator
run_case testRussianInvitationPreviewOnFreshSimulator
run_case testRussianKeyComparisonOnFreshSimulator
run_case testRussianLocalRequestOnFreshSimulator
run_case testRussianIncomingRequestOnFreshSimulator
node "$root/Tools/simulator-report.mjs"
test -s "$work/artifacts/ui-summary.json"
