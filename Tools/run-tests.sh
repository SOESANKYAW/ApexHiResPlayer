#!/bin/bash
# Runs the HiResPlayerTests XCTest suite against an available iPhone Simulator.
# Usage:
#   run-tests.sh                  auto-select booted or newest available iPhone Simulator
#   HIRES_SIM="iPhone 17" ./run-tests.sh   target a specific simulator name or UDID

set -u
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$PROJECT_DIR/HiResPlayer.xcodeproj"
LOG="$HOME/Library/Logs/HiResPlayer-tests.log"

mkdir -p "$(dirname "$LOG")"

notify() {
    /usr/bin/osascript \
        -e 'on run argv' \
        -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
        -e 'end run' \
        "$1" "$2" >/dev/null 2>&1 || true
}

if [ ! -d "$PROJECT" ]; then
    echo "Error: Could not find Xcode project at $PROJECT" >&2
    notify "Apex Hi-Res Player Tests" "Could not find HiResPlayer.xcodeproj."
    exit 1
fi

SIM_INFO=$(/usr/bin/python3 - "${HIRES_SIM:-}" <<'PY'
import json
import re
import subprocess
import sys

wanted = sys.argv[1].strip().lower()
proc = subprocess.run(
    ["/usr/bin/xcrun", "simctl", "list", "devices", "available", "-j"],
    capture_output=True,
    text=True,
)
if proc.returncode != 0 or not proc.stdout.strip():
    if proc.stderr:
        sys.stderr.write(proc.stderr)
    sys.stderr.write("Error: Could not list available iOS Simulators via xcrun simctl.\n")
    sys.exit(3)

try:
    data = json.loads(proc.stdout)
except Exception as exc:
    sys.stderr.write(f"Error parsing simctl JSON: {exc}\n")
    sys.exit(2)

devices_by_runtime = data.get("devices")
if not isinstance(devices_by_runtime, dict):
    sys.stderr.write("Unexpected simctl JSON structure: missing 'devices' map.\n")
    sys.exit(2)

candidates = []
for runtime_key, dev_list in devices_by_runtime.items():
    if not runtime_key.startswith("com.apple.CoreSimulator.SimRuntime.iOS-"):
        continue
    if not isinstance(dev_list, list):
        continue
    m = re.search(r"iOS-(\d+)-(\d+)", runtime_key)
    major = int(m.group(1)) if m else 0
    minor = int(m.group(2)) if m else 0
    for d in dev_list:
        if not isinstance(d, dict) or not d.get("isAvailable", False):
            continue
        name = d.get("name", "")
        udid = d.get("udid", "")
        state = d.get("state", "Unknown")
        if "iPhone" not in name or not udid:
            continue
        if wanted and wanted != udid.lower() and wanted not in name.lower():
            continue
        candidates.append((0 if state == "Booted" else 1, -major, -minor, name, udid, state, f"{major}.{minor}"))

if not candidates:
    sys.exit(1)

candidates.sort()
_, _, _, name, udid, state, ios_ver = candidates[0]
print(f"{udid}\t{name}\t{state}\t{ios_ver}")
PY
)
PY_RC=$?

if [ "$PY_RC" -eq 3 ]; then
    notify "Apex Hi-Res Player Tests" "xcrun simctl failed to list simulators."
    exit 1
elif [ "$PY_RC" -eq 2 ]; then
    notify "Apex Hi-Res Player Tests" "Simulator list format changed; inspect simctl."
    exit 2
elif [ "$PY_RC" -ne 0 ] || [ -z "$SIM_INFO" ]; then
    echo "Error: No available iPhone Simulator found." >&2
    notify "Apex Hi-Res Player Tests" "No available iPhone Simulator found."
    exit 1
fi

IFS=$'\t' read -r SIM_UDID SIM_NAME SIM_STATE SIM_IOS <<< "$SIM_INFO"

echo "Apex Hi-Res Player Test Runner"
echo "Project:   $PROJECT"
echo "Simulator: $SIM_NAME (iOS $SIM_IOS, $SIM_STATE, $SIM_UDID)"
echo "Log:       $LOG"
echo ""
echo "Running xcodebuild test..."

# Own build folder: names ending in .noindex are skipped by Spotlight, so the Simulator copy of the app
# doesn't show up as a second Apex Hi-Res Player on the Mac.
/usr/bin/xcodebuild \
    -project "$PROJECT" \
    -derivedDataPath "$HOME/Library/Developer/HiResPlayerTests.noindex" \
    -scheme HiResPlayer \
    -configuration Debug \
    -destination "id=$SIM_UDID" \
    test > "$LOG" 2>&1
STATUS=$?

echo ""
/usr/bin/python3 - "$LOG" "$STATUS" <<'PY'
import re
import sys

log_path, status = sys.argv[1], int(sys.argv[2])
with open(log_path, "r", encoding="utf-8", errors="replace") as f:
    lines = f.read().splitlines()

case_re = re.compile(
    r"Test Case '-\[(?:[^.\]]+\.)?([^.\]\s]+)\s+([^\]]+)\]' (passed|failed|skipped) \(([^)]+)\)\."
)
exec_re = re.compile(
    r"Executed (\d+) tests?, with (\d+) failures?(?: \((\d+) unexpected\))? in ([0-9.]+(?: \([0-9.]+\))? seconds)"
)
swift_warn_re = re.compile(r"/(?:HiResPlayer|HiResPlayerTests)/[^:\n]+\.swift:\d+(?::\d+)?: warning:")

cases = []
exec_summary = None
swift_warnings = []
failure_lines = []

for line in lines:
    m = case_re.search(line)
    if m:
        suite, method, outcome, duration = m.groups()
        cases.append((outcome.upper(), suite, method, duration))
    em = exec_re.search(line)
    if em:
        exec_summary = line.strip()
    if swift_warn_re.search(line):
        swift_warnings.append(line.strip())
    lower = line.lower()
    if (": error:" in lower or "failed (" in lower or "** test failed **" in lower) and line.strip():
        failure_lines.append(line.strip())

if cases:
    tag_map = {"passed": "PASS", "failed": "FAIL", "skipped": "SKIP"}
    print("Test Cases:")
    for tag, suite, method, duration in cases:
        print(f"  [{tag_map.get(tag.lower(), tag)}] {suite}.{method} ({duration})")
    print("")

if status == 0 and "** TEST SUCCEEDED **" in "\n".join(lines[-20:]):
    print("Result:         TEST SUCCEEDED")
elif status == 0:
    print("Result:         PASSED (exit 0)")
else:
    print(f"Result:         TEST FAILED (exit {status})")

print(f"Summary:        {exec_summary or 'No Executed summary line found'}")
print(f"Swift warnings: {len(swift_warnings)}")

if status != 0 and failure_lines:
    print("")
    print("Failure / Error Details (up to 30 lines):")
    for fl in failure_lines[:30]:
        print(f"  {fl}")
PY

NOTIFY_BODY=$(/usr/bin/python3 - "$LOG" "$STATUS" <<'PY'
import re
import sys

log_path, status = sys.argv[1], int(sys.argv[2])
with open(log_path, "r", encoding="utf-8", errors="replace") as f:
    text = f.read()

matches = re.findall(r"Executed (\d+) tests?, with (\d+) failures?", text)
if status == 0 and matches:
    total, fails = matches[-1]
    print(f"{total} tests passed ({fails} failures)")
elif status == 0:
    print("All tests succeeded")
elif matches:
    total, fails = matches[-1]
    print(f"Tests failed ({fails} of {total} failed) — check HiResPlayer-tests.log")
else:
    print("Tests failed — see Terminal or HiResPlayer-tests.log")
PY
)

notify "Apex Hi-Res Player Tests" "$NOTIFY_BODY"
exit "$STATUS"
