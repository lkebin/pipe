#!/usr/bin/env bash
# Install the Release build to a physical iPhone (build first: make ios-release).
# Usage:
#   make ios-install                 # interactive device picker
#   make ios-install DEVICE=<UDID>   # skip picker
set -euo pipefail
cd "$(dirname "$0")/.."

DD=ios/build/device
CONFIG="${CONFIG:-Release}"
APP="${APP_PATH:-$DD/Build/Products/${CONFIG}-iphoneos/Pipe.app}"

UDID="${DEVICE:-${1:-}}"

if [ -z "$UDID" ]; then
    TMP=$(mktemp)
    trap 'rm -f "$TMP" "$TMP.list"' EXIT
    xcrun devicectl list devices --json-output "$TMP" >/dev/null 2>&1
    python3 - "$TMP" > "$TMP.list" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for x in d["result"]["devices"]:
    hp = x.get("hardwareProperties", {})
    if hp.get("reality") != "physical":
        continue
    dp = x.get("deviceProperties", {})
    cp = x.get("connectionProperties", {})
    # Skip stale/unreachable device records (e.g. an old phone no longer paired
    # here): devicectl marks those tunnelState "unavailable".
    if cp.get("tunnelState") == "unavailable":
        continue
    print(f"{hp.get('udid','')}\t{dp.get('name','?')}\t{cp.get('tunnelState','?')}")
PY
    if [ ! -s "$TMP.list" ]; then
        echo "No physical device found: connect an iPhone and trust this computer." >&2
        exit 1
    fi
    echo "Available devices:"
    count=0
    while IFS=$'\t' read -r udid name state; do
        count=$((count + 1))
        printf "  [%d] %s  (%s, %s)\n" "$count" "$name" "$udid" "$state"
    done < "$TMP.list"
    printf "Select device [1-%d]: " "$count"
    read -r choice
    UDID=$(sed -n "${choice}p" "$TMP.list" | cut -f1)
    if [ -z "$UDID" ]; then
        echo "Invalid selection." >&2
        exit 1
    fi
fi

if [ ! -d "$APP" ]; then
    echo "Build product not found: $APP — run 'make ios-release' first." >&2
    exit 1
fi

echo "▶ Installing ($CONFIG, device=$UDID)…"
xcrun devicectl device install app --device "$UDID" "$APP"
echo "✓ Installed to device $UDID"