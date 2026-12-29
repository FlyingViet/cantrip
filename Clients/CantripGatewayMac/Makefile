# Standalone `Cantrip Gateway Mac.app` DMG releases are retired; Cantrip.app embeds
# CantripHomeWindow.bundle directly (`make home-window` / `make app` from the repo root).
# The CantripGatewayMac scheme stays here as the Debug build and unit-test host.
PROJECT := CantripGatewayMac.xcodeproj
SCHEME := CantripGatewayMac
XCODEGEN := $(shell command -v xcodegen 2>/dev/null || echo /opt/homebrew/bin/xcodegen)
# build/, or this checkout's folder on $CANTRIP_BUILD_ROOT when that disk is mounted (Scripts/build-dir.sh).
BUILD_DIR := $(shell Scripts/build-dir.sh)
# SwiftPM's checkouts.
SPM_DIR ?= .spm
# SwiftPM needs its scoped bare-repository cache.
XCODEBUILD := GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -destination 'platform=macOS' \
	-clonedSourcePackagesDirPath "$(SPM_DIR)"

.PHONY: project build build-for-testing test test-handoff-cards test-reply-voice

# The shared Home code is Clients/CantripIOS (module Hermes), referenced by project.yml.
project:
	$(XCODEGEN) generate

build: project
	$(XCODEBUILD) -derivedDataPath "$(BUILD_DIR)/Debug" build

build-for-testing: project
	$(XCODEBUILD) -derivedDataPath "$(BUILD_DIR)/Debug" CODE_SIGNING_ALLOWED=NO build-for-testing

test: project
	$(XCODEBUILD) -derivedDataPath "$(BUILD_DIR)/Debug" -collect-test-diagnostics never test

# A resumed handoff's result card in the Home chat, rendered in a real window: its states are
# asserted and each is saved as a PNG under $(HANDOFF_CARD_SHOTS)
# (`Scripts/cantrip-verify run macos-home-handoff-resume`).
HANDOFF_CARD_SHOTS ?= $(HOME)/.cache/Cantrip/verify/macos-home-handoff-resume
test-handoff-cards: project
	TEST_RUNNER_HANDOFF_CARD_SHOTS="$(HANDOFF_CARD_SHOTS)" $(XCODEBUILD) -derivedDataPath "$(BUILD_DIR)/Debug" \
		-collect-test-diagnostics never -only-testing:CantripGatewayMacTests/HandoffResumeMacRenderTests test

# The Phonon reply voice (`Scripts/cantrip-verify run macos-reply-voice`). With PHONON_PACK, a folder
# holding the model's files, the real model loads from the shipped file list and speaks; without it
# that one test is skipped.
PHONON_PACK ?=
test-reply-voice: project
	$(if $(PHONON_PACK),TEST_RUNNER_PHONON_PACK="$(PHONON_PACK)") $(XCODEBUILD) -derivedDataPath "$(BUILD_DIR)/Debug" \
		-collect-test-diagnostics never -only-testing:CantripGatewayMacTests/PhononVoiceTests test
