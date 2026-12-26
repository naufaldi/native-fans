#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/build-app.sh" "${1:-release}"

if [ "${NATIVEFANS_NO_OPEN:-0}" != "1" ]; then
    open "$ROOT/build/NativeFans.app"
fi
