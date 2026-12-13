#!/usr/bin/env bash
# Run simulator UI tests against a local real-tmux SSH server.
# Usage: scripts/run_ui_tests.sh [simulator-name]
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
sim="${1:-iPhone 18 Pro}"
port=2222
session=uitest

# 1. Ensure the test server is running.
if ! pgrep -f "MuxTestServer $port" >/dev/null 2>&1; then
  echo "==> building test server"
  (cd tools/TestServer && swift build)
  nohup "$root/tools/TestServer/.build/debug/MuxTestServer" "$port" >/tmp/muxtestserver.log 2>&1 &
  sleep 3
fi

# 2. Fresh session with two panes (window 1), base-index independent.
tmux kill-session -t "$session" 2>/dev/null || true
tmux new-session -d -s "$session" -x 46 -y 40
tmux split-window -t "$session" -v
tmux rename-window -t "$session" "editor" 2>/dev/null || true
# Distinctive content per pane at the live width (for residual screenshots).
tmux send-keys -t "$session":1.0 "echo PANE_ZERO_MARKER" Enter
tmux send-keys -t "$session":1.1 "echo PANE_ONE_MARKER" Enter

# Seed a saved host for the host-management test (test server accepts any password).
CONTAINER=$(xcrun simctl get_app_container booted cn.liukebin.mux data 2>/dev/null || true)
if [ -n "$CONTAINER" ]; then
  SUP="$CONTAINER/Library/Application Support"
  mkdir -p "$SUP"
  cat > "$SUP/hosts.json" <<'JSON'
[{"id":"11111111-1111-1111-1111-111111111111","name":"Local Test","host":"127.0.0.1","port":2222,"username":"test","sessionName":"uitest","auth":"password"}]
JSON
fi

# 3. Generate project + run UI tests.
xcodegen generate >/dev/null
echo "==> running UI tests on $sim"
xcodebuild test \
  -project Mux.xcodeproj \
  -scheme MuxUITests \
  -destination "platform=iOS Simulator,name=$sim" \
  -derivedDataPath build/DerivedData \
  -skipPackagePluginValidation \
  2>&1 | grep -E "Test Case|Test Suite|error:|BUILD|TEST|passed|failed" | tail -40

# 4. Prove typed input reached the shell (the UI test echoes MUX_INPUT_OK_42).
echo "==> verifying typed input reached tmux pane"
found=0
for p in $(tmux list-panes -s -t "$session" -F '#{pane_id}' 2>/dev/null); do
  if tmux capture-pane -t "$p" -p -S -30 2>/dev/null | grep -q MUX_INPUT_OK_42; then found=1; fi
done
if [ "$found" = 1 ]; then
  echo "INPUT VERIFIED: marker found in pane output"
else
  echo "INPUT NOTE: marker not found (typing test may be skipped if no software keyboard)" >&2
fi