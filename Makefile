# pipe — development Makefile
# Components: bridge (Go hub), extension (pi-pipe TS), ios (Pipe SwiftUI).

SHELL := /bin/bash

BRIDGE_DIR   := bridge
BRIDGE_BIN   := $(BRIDGE_DIR)/pipe-bridge
LISTEN       := 0.0.0.0:7473

EXT_SRC      := extension/pi-pipe.ts
EXT_DST      := $(HOME)/.pi/agent/extensions/pi-pipe.ts

IOS_DIR      := ios
SCHEME       := Pipe
BUNDLE       := cn.liukebin.pipe
SIMULATOR    := iPhone 18 Pro
DEST         := platform=iOS Simulator,name=$(SIMULATOR)
DERIVED      := $(IOS_DIR)/build/DerivedData
DEVICE_DD    := $(IOS_DIR)/build/device
APP          := $(DERIVED)/Build/Products/Debug-iphonesimulator/$(SCHEME).app

CONFIG_DIR   := $(if $(XDG_CONFIG_HOME),$(XDG_CONFIG_HOME),$(HOME)/.config)/pipe
CONFIG       := $(CONFIG_DIR)/bridge.json
PIPE_LOG     := $(CONFIG_DIR)/pi-pipe.log

DEV_LABEL    := cn.liukebin.pipe-bridge.dev
DEV_PLIST    := $(HOME)/Library/LaunchAgents/$(DEV_LABEL).plist
DEV_LOG      := $(HOME)/Library/Logs/pipe-bridge-dev.log

.DEFAULT_GOAL := help
.PHONY: help build build-bridge build-ios ios-project run-bridge icon icon-check \
        install-ext uninstall-ext install-ios launch-ios run-ios test-ios token logs dev clean \
        ios-device ios-release ios-install ios-adhoc test-go test-unit test \
        dev-service-install dev-service-restart dev-service-uninstall dev-service-logs

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

## —— Build ——

build: build-bridge build-ios ## Build bridge + iOS

build-bridge: ## Build the Go bridge binary
	cd $(BRIDGE_DIR) && go build -o pipe-bridge .
	@echo "built $(BRIDGE_BIN)"

ios-project: ## Regenerate the Xcode project (xcodegen)
	cd $(IOS_DIR) && xcodegen generate

icon: ## Regenerate AppIcon.appiconset from logo.jpeg
	python3 tools/gen-icon.py

icon-check: ## Verify committed AppIcon matches logo.jpeg
	python3 tools/gen-icon.py --check

build-ios: ios-project ## Build Pipe for the simulator
	cd $(IOS_DIR) && xcodebuild -project $(SCHEME).xcodeproj -scheme $(SCHEME) \
		-destination '$(DEST)' -derivedDataPath build/DerivedData build

## —— Bridge run ——

run-bridge: build-bridge ## Run bridge in the foreground (wss; pass TLS_CERT=... TLS_KEY=... for custom cert)
	$(BRIDGE_BIN) -listen $(LISTEN) $(if $(TLS_CERT),-tls-cert $(TLS_CERT)) $(if $(TLS_KEY),-tls-key $(TLS_KEY))

## —— Extension ——

install-ext: ## Install this repo as a local pi package (pi loads the extension from here)
	@test -d $(CURDIR)/node_modules/undici || (cd $(CURDIR) && npm install --silent)
	@rm -f $(EXT_DST) # drop legacy symlink installs to avoid double-loading
	@pi remove git:github.com/lkebin/pipe >/dev/null 2>&1 || true
	@pi install $(CURDIR)
	@echo "reload pi (/reload) or start a new pi session to activate"

uninstall-ext: ## Remove the local pi package (and legacy symlink)
	@rm -f $(EXT_DST)
	@pi remove $(CURDIR) >/dev/null 2>&1 || true
	@echo "removed local pi-pipe package"

## —— Local dev bridge service (LaunchAgent pointing at the repo binary) ——

dev-service-install: build-bridge ## Install+start a LaunchAgent running $(BRIDGE_BIN) (stops Homebrew service)
	@LISTEN=$(LISTEN) bash tools/install-dev-service.sh

dev-service-restart: build-bridge ## Rebuild and restart the local dev bridge service
	@launchctl kickstart -k gui/$$(id -u)/$(DEV_LABEL)
	@echo "restarted $(DEV_LABEL)"

dev-service-uninstall: ## Stop and remove the local dev bridge service
	@launchctl bootout gui/$$(id -u)/$(DEV_LABEL) >/dev/null 2>&1 || true
	@rm -f $(DEV_PLIST)
	@echo "stopped and removed $(DEV_LABEL)"

dev-service-logs: ## Tail the local dev bridge service log
	@tail -f $(DEV_LOG)

## —— iOS run ——

install-ios: build-ios ## Build + install Pipe on the booted simulator
	@UDID=$$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1); \
	if [ -z "$$UDID" ]; then xcrun simctl boot "$(SIMULATOR)"; sleep 3; \
		UDID=$$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1); fi; \
	xcrun simctl install "$$UDID" "$(APP)" && echo "installed $(BUNDLE) on $$UDID"

launch-ios: install-ios ## Install + launch Pipe (auto-connect with token)
	@UDID=$$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1); \
	TOKEN=$$(python3 -c "import json;print(json.load(open('$(CONFIG)'))['token'])" 2>/dev/null); \
	SIMCTL_CHILD_PIPE_BRIDGE_TOKEN=$$TOKEN xcrun simctl launch "$$UDID" $(BUNDLE)

run-ios: launch-ios ## Alias of launch-ios

test-ios: ios-project ## Run Pipe UI tests (auto-starts an idle "uitest-session")
	@bash tools/run-ui-tests.sh

test-go: ## Run bridge Go tests with race detector
	cd $(BRIDGE_DIR) && go test -race ./...

test-unit: ios-project ## Run Pipe unit tests
	cd $(IOS_DIR) && xcodebuild test -project $(SCHEME).xcodeproj -scheme $(SCHEME)Tests \
		-destination '$(DEST)' -derivedDataPath build/DerivedData

test: test-go test-unit test-ios ## Run all tests (Go + iOS unit + iOS UI)

## —— iOS device (signing: Automatic, team 4J4Z45BTCZ, cf. passx) ——

ios-device: ios-project ## Build for a generic physical iOS device (Debug)
	cd $(IOS_DIR) && xcodebuild -project $(SCHEME).xcodeproj -scheme $(SCHEME) \
		-destination 'generic/platform=iOS' -allowProvisioningUpdates -derivedDataPath build/device build

ios-release: ios-project ## Release build for physical device (-allowProvisioningUpdates)
	@mkdir -p $(DEVICE_DD)
	cd $(IOS_DIR) && xcodebuild -project $(SCHEME).xcodeproj -scheme $(SCHEME) -configuration Release \
		-destination 'generic/platform=iOS' -allowProvisioningUpdates \
		-derivedDataPath build/device build > build/device/build.log 2>&1 \
		|| (grep -E "error:" build/device/build.log | head -20 >&2; echo "build failed, log: $(DEVICE_DD)/build.log" >&2; exit 1)
	@echo "✓ Release built: $(DEVICE_DD)/Build/Products/Release-iphoneos/$(SCHEME).app"

ios-install: ios-release ## Install Release build to a physical iPhone (DEVICE=<UDID> or picker)
	@DEVICE="$(DEVICE)" bash tools/ios-install.sh

ios-adhoc: ios-project ## Archive + Ad Hoc export (IPA) + install to device
	@mkdir -p $(IOS_DIR)/build
	cd $(IOS_DIR) && xcodebuild archive -project $(SCHEME).xcodeproj -scheme $(SCHEME) -configuration Release \
		-archivePath build/$(SCHEME).xcarchive -destination 'generic/platform=iOS' \
		-allowProvisioningUpdates -derivedDataPath build/device build > build/archive.log 2>&1 \
		|| (grep -E "error:" build/archive.log | head -20 >&2; echo "archive failed: build/archive.log" >&2; exit 1)
	cd $(IOS_DIR) && xcodebuild -exportArchive -archivePath build/$(SCHEME).xcarchive \
		-exportOptionsPlist ../tools/adhoc-export.plist -exportPath build/adhoc \
		-allowProvisioningUpdates -allowProvisioningDeviceRegistration > build/export.log 2>&1 \
		|| (tail -20 build/export.log >&2; echo "export failed: build/export.log" >&2; exit 1)
	@rm -rf $(IOS_DIR)/build/adhoc/unzip && mkdir -p $(IOS_DIR)/build/adhoc/unzip
	@unzip -q $(IOS_DIR)/build/adhoc/$(SCHEME).ipa -d $(IOS_DIR)/build/adhoc/unzip
	@DEVICE="$(DEVICE)" APP_PATH=$(IOS_DIR)/build/adhoc/unzip/Payload/$(SCHEME).app bash tools/ios-install.sh

## —— Utilities ——

token: ## Print the bridge token
	@python3 -c "import json;print(json.load(open('$(CONFIG)'))['token'])" 2>/dev/null || echo "no config yet — run 'make start-bridge' first"

logs: ## Tail the pi-pipe extension log (bridge logs to its foreground terminal)
	@tail -f $(PIPE_LOG)

dev: install-ext launch-ios ## Install extension + iOS app (run 'make run-bridge' separately)
	@echo "now run 'make run-bridge' in another terminal"

clean: ## Remove build artifacts
	rm -rf $(IOS_DIR)/build $(BRIDGE_BIN)
	@echo "cleaned"