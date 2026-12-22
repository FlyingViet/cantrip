cask "cantrip" do
  version "1.1.42"
  sha256 "91742b3730773496aa0880c489186fbcd00aa2c72f9735ab1a9177d9a6870b0b"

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
