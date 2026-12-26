# Pipe

Pipe lets you drive live [pi](https://github.com/earendil-works/pi) agent sessions from an iPhone.

Components:
- **pipe-bridge** (Go): WSS hub that connects pi extensions and iOS clients; also launches new sessions via tmux and serves directory browsing.
- **pi-pipe** (TypeScript, pi extension, published as [`@lkebin/pi-pipe`](https://www.npmjs.com/package/@lkebin/pi-pipe)): runs inside each live pi process and registers the session with the bridge.
- **Pipe** (SwiftUI iOS app): chat UI to browse sessions, continue conversations, and create new sessions.

## Install

```sh
# bridge (prebuilt binaries, macOS/Linux/Windows)
brew tap lkebin/tap && brew install lkebin/tap/pipe-bridge
brew services start lkebin/tap/pipe-bridge

# pi extension
pi install npm:@lkebin/pi-pipe@0.1.3
```

Configuration lives in `$XDG_CONFIG_HOME/pipe/bridge.json` (default `~/.config/pipe/bridge.json`); the extension and bridge read the same token from there. Override with `PIPE_BRIDGE_URL` / `PIPE_BRIDGE_TOKEN`.

## Layout

- `bridge/` — Go bridge (`go test -race ./...`)
- `extension/` — pi extension source (published to npm as `pi-pipe`)
- `ios/` — SwiftUI app
- `docs/` — design specs and plans
- `Makefile` — dev helpers (`make build`, `make test-go`, `make test-unit`, `make test-ios`)

## Local development

```sh
# bridge: build + run as a user LaunchAgent pointing at the repo binary
make dev-service-install      # stops the Homebrew service first
make dev-service-restart      # rebuild + restart after code changes
make dev-service-logs

# pi extension: load the repo directly via pi's local package support
make install-ext              # pi install $(pwd)
```
