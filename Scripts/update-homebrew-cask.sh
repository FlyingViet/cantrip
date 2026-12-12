#!/bin/bash
# Updates Casks/cantrip.rb with an immutable versioned DMG release and its exact SHA-256 checksum,
# then verifies Ruby syntax and required stanzas (no curl/installer scripts, pinned sha256).
#
#   Scripts/update-homebrew-cask.sh <version> <sha256> [cask_path]
set -euo pipefail

VERSION="${1:?usage: Scripts/update-homebrew-cask.sh <version> <sha256> [cask_path]}"
SHA256="${2:?usage: Scripts/update-homebrew-cask.sh <version> <sha256> [cask_path]}"
CASK="${3:-$(cd "$(dirname "$0")/.." && pwd)/Casks/cantrip.rb}"

if ! printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$'; then
    echo "Invalid version: $VERSION" >&2
    exit 1
fi
if ! printf '%s' "$SHA256" | grep -Eq '^[0-9a-f]{64}$'; then
    echo "Invalid SHA-256 checksum (expected 64 lowercase hex chars): $SHA256" >&2
    exit 1
fi

TMP=$(mktemp "${CASK}.tmp.XXXXXX")
trap 'rm -f "$TMP"' EXIT

cat > "$TMP" <<EOF
cask "cantrip" do
  version "$VERSION"
  sha256 "$SHA256"

  url "https://github.com/FlyingViet/cantrip/releases/download/v#{version}/Cantrip-#{version}.dmg"
  name "Cantrip"
  desc "Local-first macOS AI launcher, coding harness, and companion gateway"
  homepage "https://github.com/FlyingViet/cantrip"

  depends_on macos: ">= :sonoma"

  app "Cantrip.app"
  binary "#{appdir}/Cantrip.app/Contents/Resources/bin/cantrip"

  zap trash: [
    "~/Library/Application Support/Cantrip",
    "~/Library/Caches/com.cantrip.launcher",
    "~/Library/Preferences/com.cantrip.launcher.plist",
    "~/.cache/Cantrip",
  ]
end
EOF

ruby -c "$TMP" >/dev/null
mv "$TMP" "$CASK"
trap - EXIT
echo "Updated $CASK to v$VERSION ($SHA256)"
