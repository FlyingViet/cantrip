#!/bin/bash
# Assembles an unsigned Cantrip.app at the given path from `make build` and `make home-window`
# output: the binary, Info.plist stamped with the build identity and date, the icon, the helper
# scripts (CantripInstall.bundledScripts), the native MCP relay, the background engine's login
# agent, and the Home window plug-in and the cluster store when they were built.
# `make app` signs it with the development identity; Scripts/release-mac.sh with Developer ID.
#
#   BUILD_DIR=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path) \
#       Scripts/assemble-app.sh path/to/Cantrip.app
set -euo pipefail
cd "$(dirname "$0")/.."

DEST="${1:?usage: Scripts/assemble-app.sh <path to Cantrip.app>}"
BIN_DIR="${BUILD_DIR:?set BUILD_DIR to swift build --show-bin-path}"
APP_NAME="${APP_NAME:-Cantrip}"
SCRIPTS=(cantrip cantrip-mcp mcp-on-demand messages-send mail-refresh sim-watch.py)

rm -rf "$DEST"
mkdir -p "$DEST/Contents/MacOS" "$DEST/Contents/Resources/bin"
cp "$BIN_DIR/$APP_NAME" "$DEST/Contents/MacOS/"
# Not named Info.plist in the checkout: a folder holding Info.plist or Resources/Info.plist is a
# bundle to macOS, so a test or QA binary run from a checkout would take Cantrip's bundle ID and
# write Cantrip's real settings.
cp Resources/Cantrip-Info.plist "$DEST/Contents/Info.plist"

BUILD_ID=$(git describe --always --dirty --match 'v[0-9]*' 2>/dev/null || echo unknown)
case "$BUILD_ID" in *-dirty)
    BUILD_ID="$BUILD_ID-$(git diff HEAD 2>/dev/null | cksum | cut -d' ' -f1)";;
esac
plutil -replace CantripBuildIdentity -string "$BUILD_ID" "$DEST/Contents/Info.plist"
plutil -replace CantripBuildDate -string "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" "$DEST/Contents/Info.plist"

if [ -f Resources/AppIcon.icns ]; then cp Resources/AppIcon.icns "$DEST/Contents/Resources/"; fi
for script in "${SCRIPTS[@]}"; do cp -p "Scripts/$script" "$DEST/Contents/Resources/bin/"; done
# The native MCP relay (Scripts/cantrip-mcp-relay.c): backends run one per relayed server in every
# session, so it replaces the cantrip-mcp script there (about 1 MB a copy instead of 8).
clang -O2 -Wall -Werror -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
    -o "$DEST/Contents/Resources/bin/cantrip-mcp-relay" Scripts/cantrip-mcp-relay.c
# The background engine's login agent (BackgroundEngine.swift), named after the bundle identifier.
BUNDLE_ID=$(plutil -extract CFBundleIdentifier raw "$DEST/Contents/Info.plist")
EXECUTABLE=$(plutil -extract CFBundleExecutable raw "$DEST/Contents/Info.plist")
mkdir -p "$DEST/Contents/Library/LaunchAgents"
bash Scripts/engine-agent-plist.sh "$BUNDLE_ID" "$EXECUTABLE" "$DEST/Contents/Library/LaunchAgents/$BUNDLE_ID.engine.plist"
if [ -d .build/home-window/CantripHomeWindow.bundle ]; then
    mkdir -p "$DEST/Contents/PlugIns"
    ditto .build/home-window/CantripHomeWindow.bundle "$DEST/Contents/PlugIns/CantripHomeWindow.bundle"
fi
# The store a device runs only while it votes in a cluster (Scripts/cluster-store), when it was built.
if [ -x .build/cluster-store/cantrip-store ]; then
    mkdir -p "$DEST/Contents/Helpers"
    cp .build/cluster-store/cantrip-store "$DEST/Contents/Helpers/cantrip-store"
fi
bash Scripts/verify-macos-architectures.sh "$DEST"
