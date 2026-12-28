cask "cantrip" do
  version "1.1.48"
  sha256 "23993ffb177e68a9b0a09c4cea5792cbb48da1bc501fd53dbbc7d4fb32fcc02d"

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
