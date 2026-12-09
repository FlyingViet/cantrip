# Standalone `Cantrip Gateway Mac.app` DMG releases are retired; Cantrip.app embeds
# CantripHomeWindow.bundle directly (`make home-window` / `make app` from the repo root).
# The CantripGatewayMac scheme stays here as the Debug build and unit-test host.
PROJECT := CantripGatewayMac.xcodeproj
SCHEME := CantripGatewayMac
# build/, or this checkout's folder on $CANTRIP_BUILD_ROOT when that disk is mounted (Scripts/build-dir.sh).
BUILD_DIR := $(shell Scripts/build-dir.sh)
# SwiftPM's checkouts.
SPM_DIR ?= .spm
# SwiftPM needs its scoped bare-repository cache.
XCODEBUILD := GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -destination 'platform=macOS' \
	-clonedSourcePackagesDirPath "$(SPM_DIR)"

.PHONY: project build test

# The shared Home code is Clients/CantripIOS (module Hermes), referenced by project.yml.
project:
	xcodegen generate

build: project
	$(XCODEBUILD) -derivedDataPath "$(BUILD_DIR)/Debug" build

test: project
	$(XCODEBUILD) -derivedDataPath "$(BUILD_DIR)/Debug" -collect-test-diagnostics never test
