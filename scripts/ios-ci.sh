#!/bin/bash
# Shared by GitHub-hosted macOS and the private M5's isolated checkout.
set -euo pipefail
xcodegen generate
# Prefer an already booted iPhone and avoid creating or cloning simulators.
udid=${IOS_CI_SIMULATOR_UDID:-}
if [[ -z "$udid" ]]; then
  udid=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [d for runtime, devices in json.load(sys.stdin)["devices"].items()
          if ".iOS-" in runtime for d in devices if ".iPhone-" in d.get("deviceTypeIdentifier", "")
          and d["state"] in ("Shutdown", "Booted")]
if not phones:
    sys.exit("No iPhone simulator available for the selected Xcode")
print(min(phones, key=lambda d: d["state"] != "Booted")["udid"])')
fi
echo "Testing on $udid"
common=(-project MuesliiOS.xcodeproj -scheme Muesli CODE_SIGNING_ALLOWED=NO)
if [[ -n "${MUESLI_IOS_DERIVED_DATA:-}" ]]; then
  common+=(-derivedDataPath "$MUESLI_IOS_DERIVED_DATA")
elif [[ -n "${RUNNER_TEMP:-}" ]]; then
  common+=(-derivedDataPath "$RUNNER_TEMP/MuesliIOSDerivedData")
fi
xcodebuild "${common[@]}" -destination 'generic/platform=iOS Simulator' build
# CI simulators do not reliably present Live Activities in the Dynamic Island.
result=0
xcodebuild test "${common[@]}" -destination "platform=iOS Simulator,id=$udid" \
  -parallel-testing-enabled NO \
  -skip-testing:MuesliUITests/MuesliSmokeUITests/testShortcutWaveformInDynamicIsland \
  -enableCodeCoverage YES -resultBundlePath TestResults.xcresult || result=$?
if [[ -d TestResults.xcresult ]]; then
  xcrun xccov view --report --json TestResults.xcresult > coverage.json
  python3 scripts/coverage-summary.py coverage.json | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
fi
exit "$result"
