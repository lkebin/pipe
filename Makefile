# pipe — development Makefile
# Components: bridge (Go hub), extension (pi-pipe TS), ios (PipeChat SwiftUI).

SHELL := /bin/bash

BRIDGE_DIR   := bridge
BRIDGE_BIN   := $(BRIDGE_DIR)/pipe-bridge
LISTEN       := 127.0.0.1:7777
BRIDGE_LOG   := /tmp/pipe-bridge.log

EXT_SRC      := extension/pi-pipe.ts
EXT_DST      := $(HOME)/.pi/agent/extensions/pi-pipe.ts

IOS_DIR      := ios
SCHEME       := PipeChat
BUNDLE       := cn.liukebin.pipechat
SIMULATOR    := iPhone 18 Pro
DEST         := platform=iOS Simulator,name=$(SIMULATOR)
DERIVED      := $(IOS_DIR)/build/DerivedData
APP          := $(DERIVED)/Build/Products/Debug-iphonesimulator/$(SCHEME).app

CONFIG       := $(HOME)/.pipe-bridge/config.json
PIPE_LOG     := $(HOME)/.pipe-bridge/pi-pipe.log

.DEFAULT_GOAL := help
.PHONY: help build build-bridge build-ios ios-project run-bridge start-bridge stop-bridge restart-bridge \
        install-ext uninstall-ext install-ios launch-ios run-ios test-ios token logs dev clean

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

## —— Build ——

build: build-bridge build-ios ## Build bridge + iOS

build-bridge: ## Build the Go bridge binary
	cd $(BRIDGE_DIR) && go build -o pipe-bridge .
	@echo "built $(BRIDGE_BIN)"

ios-project: ## Regenerate the Xcode project (xcodegen)
	cd $(IOS_DIR) && xcodegen generate

build-ios: ios-project ## Build PipeChat for the simulator
	cd $(IOS_DIR) && xcodebuild -project $(SCHEME).xcodeproj -scheme $(SCHEME) \
		-destination '$(DEST)' -derivedDataPath build/DerivedData build

## —— Bridge run ——

run-bridge: build-bridge ## Run bridge in the foreground
	$(BRIDGE_BIN) -listen $(LISTEN)

start-bridge: build-bridge ## Start bridge in the background (log: /tmp/pipe-bridge.log)
	@pkill -f "pipe-bridge -listen" 2>/dev/null || true
	@sleep 1
	@nohup $(BRIDGE_BIN) -listen $(LISTEN) > $(BRIDGE_LOG) 2>&1 &
	@sleep 2
	@echo "bridge started on $(LISTEN)"
	@tail -1 $(BRIDGE_LOG)

stop-bridge: ## Stop the background bridge
	@pkill -f "pipe-bridge -listen" 2>/dev/null && echo "bridge stopped" || echo "bridge not running"

restart-bridge: stop-bridge start-bridge ## Restart the background bridge

## —— Extension ——

install-ext: ## Symlink pi-pipe into pi's global extensions dir
	@mkdir -p $(dir $(EXT_DST))
	@ln -sf $(CURDIR)/$(EXT_SRC) $(EXT_DST)
	@echo "installed $(EXT_DST) -> $(CURDIR)/$(EXT_SRC)"
	@echo "reload pi (/reload) or start a new pi session to activate"

uninstall-ext: ## Remove the pi-pipe extension symlink
	@rm -f $(EXT_DST) && echo "removed $(EXT_DST)"

## —— iOS run ——

install-ios: build-ios ## Build + install PipeChat on the booted simulator
	@UDID=$$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1); \
	if [ -z "$$UDID" ]; then xcrun simctl boot "$(SIMULATOR)"; sleep 3; \
		UDID=$$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1); fi; \
	xcrun simctl install "$$UDID" "$(APP)" && echo "installed $(BUNDLE) on $$UDID"

launch-ios: install-ios ## Install + launch PipeChat (auto-connect with token)
	@UDID=$$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1); \
	TOKEN=$$(python3 -c "import json;print(json.load(open('$(CONFIG)'))['token'])" 2>/dev/null); \
	SIMCTL_CHILD_PIPE_BRIDGE_TOKEN=$$TOKEN xcrun simctl launch "$$UDID" $(BUNDLE)

run-ios: launch-ios ## Alias of launch-ios

test-ios: ios-project ## Run PipeChat UI tests
	cd $(IOS_DIR) && TEST_RUNNER_PIPE_BRIDGE_TOKEN=$$(python3 -c "import json;print(json.load(open('$(CONFIG)'))['token'])" 2>/dev/null) \
		xcodebuild test -project $(SCHEME).xcodeproj -scheme $(SCHEME)UITests \
		-destination '$(DEST)' -derivedDataPath build/DerivedData

## —— Utilities ——

token: ## Print the bridge token
	@python3 -c "import json;print(json.load(open('$(CONFIG)'))['token'])" 2>/dev/null || echo "no config yet — run 'make start-bridge' first"

logs: ## Tail bridge + pi-pipe logs
	@tail -f $(BRIDGE_LOG) $(PIPE_LOG)

dev: start-bridge install-ext launch-ios ## One-shot: bridge + extension + iOS app
	@echo "dev environment ready — open http://$(LISTEN)/ for the web client"

clean: ## Remove build artifacts
	rm -rf $(IOS_DIR)/build $(BRIDGE_BIN)
	@echo "cleaned"