cask "safarier" do
  version "1.5.10"

  on_arm do
    sha256 "54561611c0d4126d272607705c7798e5da5d6bacaafd938e7b1516253c841c81"

    url "https://github.com/panda-z519/safarier/releases/download/v#{version}/Safarier-v#{version}-macOS-arm64.zip"
  end
  on_intel do
    sha256 "0b25d8c7c63e186476c0ad577e4be5a985f4710ea35e7987e09f8d18e784ab35"

    url "https://github.com/panda-z519/safarier/releases/download/v#{version}/Safarier-v#{version}-macOS-x86_64.zip"
  end

  name "Safarier"
  desc "Native Safari multi-environment browser with isolated profiles"
  homepage "https://github.com/panda-z519/safarier"

  livecheck do
    url "https://github.com/panda-z519/safarier/releases/latest"
    strategy :github_latest
  end

  # The app downloads and replaces itself from About → Check for Updates…
  auto_updates true
  depends_on macos: :sonoma

  app "Safarier.app"

  uninstall quit: "sh.safarier.app"

  zap trash: [
    "~/.agents/skills/safarier-browser",
    "~/.claude-ifrr/skills/safarier-browser",
    "~/.claude/skills/safarier-browser",
    "~/Library/Application Support/Safarier",
    "~/Library/Caches/sh.safarier.app",
    "~/Library/Cookies/sh.safarier.app.binarycookies",
    "~/Library/HTTPStorages/sh.safarier.app",
    "~/Library/Preferences/sh.safarier.app.plist",
    "~/Library/Saved Application State/sh.safarier.app.savedState",
    "~/Library/WebKit/sh.safarier.app",
  ]

  caveats <<~EOS
    Safarier is ad-hoc signed and not notarized by Apple, so macOS asks for
    confirmation on first launch. If macOS only shows "Open Anyway" in
    System Settings → Privacy & Security, approve it there and open the app again.

    Update with the app's own About → Check for Updates…, or run:
      brew upgrade --cask safarier
  EOS
end
