cask "cantrip" do
  version "1.1.47"
  sha256 "470327feb65cddbf0b9e6d7b2ac4cdcba0fbf3c382a0628d255c29e738bde61e"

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
