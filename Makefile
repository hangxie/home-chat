FLUTTER ?= flutter
DART ?= dart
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

.PHONY: help deps format format-check analyze test check \
        run-ios run-android build-ios-sim build-ios build-apk build-aab clean _run

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  %-16s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

deps: ## Fetch Flutter dependencies
	$(FLUTTER) pub get

format: ## Format Dart sources in place
	$(DART) format lib test

format-check: ## Verify Dart formatting without modifying files
	$(DART) format --output=none --set-exit-if-changed lib test

analyze: ## Run static analysis
	$(FLUTTER) analyze

test: ## Run unit, integration, and widget tests
	$(FLUTTER) test

check: format-check analyze test ## Run formatting check, static analysis, and tests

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
