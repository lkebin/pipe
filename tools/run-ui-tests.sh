#!/usr/bin/env bash
# Run PipeChat UI tests. Starts a dedicated idle pi session named
# "uitest-session" so the tests always talk to a responsive session
# (never the user's currently-running session).
set -uo pipefail
cd "$(dirname "$0")/.."

CONFIG="$HOME/.pipe-bridge/config.json"
TOKEN=$(python3 -c "import json;print(json.load(open('$CONFIG'))['token'])" 2>/dev/null || true)

cleanup() { pkill -f "name uitest-session" 2>/dev/null || true; }
trap cleanup EXIT

( (echo '{"id":"1","type":"get_state"}'; sleep 300) | \
	pi --mode rpc --no-session --name uitest-session >/tmp/pipe-uitest-pi.log 2>&1 & )
sleep 7

cd ios
TEST_RUNNER_PIPE_BRIDGE_TOKEN="$TOKEN" xcodebuild test \
	-project PipeChat.xcodeproj -scheme PipeChatUITests \
	-destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
	-derivedDataPath build/DerivedData "$@"
