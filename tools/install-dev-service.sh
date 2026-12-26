#!/usr/bin/env bash
# Install/start a user LaunchAgent that runs the repo's local bridge binary
# (for development). Stops the Homebrew pipe-bridge service first so the port
# is free.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="cn.liukebin.pipe-bridge.dev"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/pipe-bridge-dev.log"
LISTEN="${LISTEN:-0.0.0.0:7473}"
BIN="$ROOT/bridge/pipe-bridge"

if [ ! -x "$BIN" ]; then
  echo "missing $BIN — run 'make build-bridge' first" >&2
  exit 1
fi

brew services stop lkebin/tap/pipe-bridge >/dev/null 2>&1 || true
mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$BIN</string>
		<string>-listen</string>
		<string>$LISTEN</string>
	</array>
	<key>WorkingDirectory</key><string>$ROOT</string>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>StandardOutPath</key><string>$LOG</string>
	<key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF

plutil -lint "$PLIST" >/dev/null
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "started $LABEL -> $BIN (log: $LOG)"
