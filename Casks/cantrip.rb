cask "cantrip" do
  version "1.1.41"
  sha256 "81c1538fbaa6254dacbd63f71e5c18a95039ac06291c285e9872011db7a912ab"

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
