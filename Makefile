FLUTTER ?= flutter
DART ?= dart
GO ?= go
ENV_FILE ?= .env.local

# Auto-detect Homebrew Android SDK when ANDROID_HOME is not set in the shell.
ifeq ($(origin ANDROID_HOME), undefined)
  ifneq ($(wildcard /opt/homebrew/share/android-commandlinetools),)
    export ANDROID_HOME := /opt/homebrew/share/android-commandlinetools
  endif
endif

# Build a temporary chmod-600 JSON file for --dart-define-from-file from ENV_FILE
# (if present) and exported shell environment variables (supporting both STT_* / LLM_* / TTS_*
# and ray-images CHAT_* names), so tokens never appear in command-line arguments or ps output.
define run_with_defines
	@tmpdir="$$(mktemp -d "$${TMPDIR:-/tmp}/home-chat.XXXXXX")"; \
	trap 'rm -rf "$$tmpdir"' EXIT INT TERM; \
	chmod 700 "$$tmpdir"; \
	defs="$$tmpdir/defines.json"; \
	ENV_FILE="$(ENV_FILE)" python3 tool/write_defines.py "$$defs"; \
	$(1) --dart-define-from-file="$$defs"
endef

.PHONY: help deps format format-check analyze test check client-check web-test \
        server-run server-build server-binaries server-test server-check \
        run-ios run-android build-ios-sim build-ios build-apk build-aab clean _run

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  %-16s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

deps: ## Fetch Flutter dependencies
	$(FLUTTER) pub get

format: ## Format Dart and Go sources in place
	$(DART) format lib test
	cd server && gofmt -w .

format-check: ## Verify Dart and Go formatting without modifying files
	$(DART) format --output=none --set-exit-if-changed lib test
	@unformatted="$$(cd server && gofmt -l .)"; \
	if [ -n "$$unformatted" ]; then echo "Unformatted Go files:"; echo "$$unformatted"; exit 1; fi

analyze: ## Run Flutter static analysis and Go vet
	$(FLUTTER) analyze
	cd server && $(GO) vet ./...

test: ## Run Flutter and Go unit/integration tests
	$(FLUTTER) test
	cd server && $(GO) test -race ./...

web-test: ## Run web client regression tests
	node --test server/web/*.test.cjs

client-check: ## Check Flutter formatting, analysis and tests
	$(DART) format --output=none --set-exit-if-changed lib test
	$(FLUTTER) analyze
	$(FLUTTER) test

check: client-check server-check ## Run all client and server checks

# go run needs explicit VCS stamping in a checkout. Source archives still report devel.
server-run: SHELL := /bin/bash
server-run: ## Run the Go server and save a copy of terminal output under build/
	@set -eo pipefail; \
	mkdir -p build; \
	log="build/server-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; \
	(umask 077; set -C; : > "$$log"); \
	echo "Server log: $$log"; \
	(cd server && $(GO) run -buildvcs=true ./cmd/home-chat) 2>&1 | tee -i -a "$$log"

server-build: ## Build the pure-Go HomeChat server binary (CGO_ENABLED=0)
	cd server && CGO_ENABLED=0 $(GO) build -trimpath -o ../build/home-chat ./cmd/home-chat

server-binaries: ## Cross-compile Linux amd64 and arm64 servers with SHA-256 checksums
	mkdir -p build/server
	@set -e; for arch in amd64 arm64; do \
		CGO_ENABLED=0 GOOS=linux GOARCH=$$arch $(GO) -C server build -trimpath -ldflags="-s -w" -o ../build/server/home-chat-linux-$$arch ./cmd/home-chat; \
	done
	cd build/server && { \
		if command -v sha256sum >/dev/null; then sha256sum home-chat-linux-amd64 home-chat-linux-arm64; \
		else shasum -a 256 home-chat-linux-amd64 home-chat-linux-arm64; fi; \
	} > SHA256SUMS

server-test: ## Run Go server tests with race detector
	cd server && $(GO) test -race -v ./...

server-check: web-test ## Verify Go formatting, vet, tests, and build
	@unformatted="$$(cd server && gofmt -l .)"; \
	if [ -n "$$unformatted" ]; then echo "Unformatted Go files:"; echo "$$unformatted"; exit 1; fi
	cd server && $(GO) vet ./... && $(GO) test -race ./... && CGO_ENABLED=0 $(GO) build -o /dev/null ./cmd/home-chat

run-ios: ## Run on connected iOS device or simulator (optional DEVICE=<id>)
	@dev="$(DEVICE)"; \
	if [ -z "$$dev" ]; then \
		dev="$$($(FLUTTER) devices --machine | python3 -c "import json,sys; ds=json.load(sys.stdin); print(next((d['id'] for d in ds if d.get('targetPlatform','').startswith('ios')), ''))")"; \
	fi; \
	if [ -z "$$dev" ]; then \
		echo "No iOS device/simulator connected. Launch one with 'flutter emulators --launch apple_ios_simulator' or pass DEVICE=<id>." >&2; \
		exit 1; \
	fi; \
	$(MAKE) --no-print-directory _run DEVICE="$$dev"

run-android: ## Run on connected Android device or emulator (optional DEVICE=<id>)
	@dev="$(DEVICE)"; \
	if [ -z "$$dev" ]; then \
		dev="$$($(FLUTTER) devices --machine | python3 -c "import json,sys; ds=json.load(sys.stdin); print(next((d['id'] for d in ds if d.get('targetPlatform','').startswith('android')), ''))")"; \
	fi; \
	if [ -z "$$dev" ]; then \
		echo "No Android device/emulator connected. Launch one with 'flutter emulators --launch <id>' or pass DEVICE=<id>." >&2; \
		exit 1; \
	fi; \
	$(MAKE) --no-print-directory _run DEVICE="$$dev"

_run:
	$(call run_with_defines,$(FLUTTER) run -d "$(DEVICE)")

build-ios-sim: ## Build iOS simulator app (no codesign)
	$(call run_with_defines,$(FLUTTER) build ios --simulator --no-codesign)

build-ios: ## Build release iOS app (no codesign)
	$(call run_with_defines,$(FLUTTER) build ios --release --no-codesign)

build-apk: ## Build release Android APK
	$(call run_with_defines,$(FLUTTER) build apk --release)

build-aab: ## Build release Android App Bundle
	$(call run_with_defines,$(FLUTTER) build appbundle --release)

clean: ## Remove build artifacts
	$(FLUTTER) clean
	rm -f build/home-chat
