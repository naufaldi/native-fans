#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 3 ]; then
    echo "Usage: $0 <pid> <seconds> <label>" >&2
    exit 2
fi

PID="$1"
SECONDS_TOTAL="$2"
LABEL="$3"
INTERVAL=2
SAMPLES=$((SECONDS_TOTAL / INTERVAL))

if ! kill -0 "$PID" 2>/dev/null; then
    echo "Process $PID is not running" >&2
    exit 1
fi

CPU_VALUES=()
RSS_VALUES=()

for ((i=0; i<SAMPLES; i++)); do
    if ! kill -0 "$PID" 2>/dev/null; then
        break
    fi
    LINE="$(ps -o %cpu=,rss= -p "$PID" 2>/dev/null | xargs || true)"
    if [ -n "$LINE" ]; then
        CPU="$(echo "$LINE" | awk '{print $1}')"
        RSS_KB="$(echo "$LINE" | awk '{print $2}')"
        CPU_VALUES+=("$CPU")
        RSS_VALUES+=("$RSS_KB")
    fi
    sleep "$INTERVAL"
done

python3 - "$LABEL" "${#CPU_VALUES[@]}" "${CPU_VALUES[*]}" "${RSS_VALUES[*]}" <<'PY'
import sys

label = sys.argv[1]
count = int(sys.argv[2])
cpus = [float(x) for x in sys.argv[3].split()] if sys.argv[3] else []
rss_mb = [float(x) / 1024.0 for x in sys.argv[4].split()] if sys.argv[4] else []

if not cpus:
    print(f"{label}: no samples collected")
    sys.exit(1)

mean_cpu = sum(cpus) / len(cpus)
max_cpu = max(cpus)
mean_rss = sum(rss_mb) / len(rss_mb)
max_rss = max(rss_mb)

print(f"{label}: samples={count} mean_cpu={mean_cpu:.2f}% max_cpu={max_cpu:.2f}% mean_rss={mean_rss:.1f}MB max_rss={max_rss:.1f}MB")
PY
