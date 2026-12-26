#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "==> Checking structural SMC write isolation..."

# 1. Verify non-helper source trees contain no SMC write symbols or write command constants
FORBIDDEN_PATTERN='SMCWriteKit|SMCFanWriter|SMC_CMD_WRITE_BYTES|smcCmdWriteBytes|writeAllowlistedFanKeyLocked|writeKey'
CHECK_DIRS=(
    "Sources/CSMC"
    "Sources/SMCKit"
    "Sources/ThermalSensors"
    "Sources/FanCore"
    "Sources/NativeFans"
    "Sources/nativefans-probe"
)

for dir in "${CHECK_DIRS[@]}"; do
    if grep -rnE "$FORBIDDEN_PATTERN" "$dir" >/dev/null 2>&1; then
        echo "FAIL: Forbidden SMC write symbol found in $dir:"
        grep -rnE "$FORBIDDEN_PATTERN" "$dir"
        exit 1
    fi
done

# 2. Verify via `swift package describe --type json` that ONLY NativeFansHelper depends on SMCWriteKit
python3 - <<'PY'
import json, subprocess, sys

raw = subprocess.check_output(["swift", "package", "describe", "--type", "json"], text=True)
pkg = json.loads(raw)
violators = []
for target in pkg.get("targets", []):
    name = target.get("name")
    deps = target.get("target_dependencies", [])
    if "SMCWriteKit" in deps and name != "NativeFansHelper":
        violators.append(name)

if violators:
    print(f"FAIL: Targets other than NativeFansHelper depend on SMCWriteKit: {violators}")
    sys.exit(1)

print("PASS: Only NativeFansHelper depends on SMCWriteKit, and no SMC write symbols exist outside SMCWriteKit/NativeFansHelper.")
PY
