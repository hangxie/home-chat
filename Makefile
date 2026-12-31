FLUTTER ?= flutter
DART ?= dart

# Auto-detect Homebrew Android SDK when ANDROID_HOME is not set in the shell.
ifeq ($(origin ANDROID_HOME), undefined)
  ifneq ($(wildcard /opt/homebrew/share/android-commandlinetools),)
    export ANDROID_HOME := /opt/homebrew/share/android-commandlinetools
  endif
endif

# Optional build/run defaults (can also be edited anytime inside Settings).
# Example: make run-ios STT_URL=https://stt.example/v1 LLM_URL=https://llm.example/v1 TTS_URL=https://tts.example/v1
DART_DEFINES :=
ifneq ($(STT_URL),)
  DART_DEFINES += --dart-define=STT_URL=$(STT_URL)
endif
ifneq ($(STT_MODEL),)
  DART_DEFINES += --dart-define=STT_MODEL=$(STT_MODEL)
endif
ifneq ($(LLM_URL),)
  DART_DEFINES += --dart-define=LLM_URL=$(LLM_URL)
endif
ifneq ($(LLM_MODEL),)
  DART_DEFINES += --dart-define=LLM_MODEL=$(LLM_MODEL)
endif
ifneq ($(TTS_URL),)
  DART_DEFINES += --dart-define=TTS_URL=$(TTS_URL)
endif
ifneq ($(TTS_MODEL),)
  DART_DEFINES += --dart-define=TTS_MODEL=$(TTS_MODEL)
endif
ifneq ($(VOICE),)
  DART_DEFINES += --dart-define=VOICE=$(VOICE)
endif
ifneq ($(STT_TOKEN),)
  DART_DEFINES += --dart-define=STT_TOKEN=$(STT_TOKEN)
endif
ifneq ($(LLM_TOKEN),)
  DART_DEFINES += --dart-define=LLM_TOKEN=$(LLM_TOKEN)
endif
ifneq ($(TTS_TOKEN),)
  DART_DEFINES += --dart-define=TTS_TOKEN=$(TTS_TOKEN)
endif

.PHONY: help deps format format-check analyze test check \
        run-ios run-android build-ios-sim build-ios build-apk build-aab clean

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
	$(FLUTTER) run -d "$$dev" $(DART_DEFINES)

run-android: ## Run on connected Android device or emulator (optional DEVICE=<id>)
	@dev="$(DEVICE)"; \
	if [ -z "$$dev" ]; then \
		dev="$$($(FLUTTER) devices --machine | python3 -c "import json,sys; ds=json.load(sys.stdin); print(next((d['id'] for d in ds if d.get('targetPlatform','').startswith('android')), ''))")"; \
	fi; \
	if [ -z "$$dev" ]; then \
		echo "No Android device/emulator connected. Launch one with 'flutter emulators --launch <id>' or pass DEVICE=<id>." >&2; \
		exit 1; \
	fi; \
	$(FLUTTER) run -d "$$dev" $(DART_DEFINES)

build-ios-sim: ## Build iOS simulator app (no codesign)
	$(FLUTTER) build ios --simulator --no-codesign $(DART_DEFINES)

build-ios: ## Build release iOS app (no codesign)
	$(FLUTTER) build ios --release --no-codesign $(DART_DEFINES)

build-apk: ## Build release Android APK
	$(FLUTTER) build apk --release $(DART_DEFINES)

build-aab: ## Build release Android App Bundle
	$(FLUTTER) build appbundle --release $(DART_DEFINES)

clean: ## Remove build artifacts
	$(FLUTTER) clean
