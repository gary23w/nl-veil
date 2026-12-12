cask "agent-garrett-desktop" do
  version "1.1.51"
  sha256 arm:          "47169c11fda14c8caa653470bb50c21421818571e99fa5ed0366393ee0807fe3",
         intel:        "47169c11fda14c8caa653470bb50c21421818571e99fa5ed0366393ee0807fe3",
         arm64_linux:  "9b117a27acbe1ec2904d84fe8faff5a5c84fa023c68d8039dac27912609b06ea",
         x86_64_linux: "d43c0e8ade81c2ec71a183f84c74bd574d0abf66c9df4cc9536f5df885da47d4"

  on_macos do
    url "https://github.com/gary23w/agent-garrett/releases/download/v#{version}/Agent-Garrett-#{version}-universal-macos.zip"
    depends_on macos: :ventura

    app "Agent Garrett.app"
  end
  on_linux do
    cpu = on_arch_conditional arm: "aarch64", intel: "x86_64"
    url "https://github.com/gary23w/agent-garrett/releases/download/v#{version}/Agent-Garrett-#{version}-#{cpu}.AppImage"

    app_image "Agent-Garrett-#{version}-#{cpu}.AppImage", target: "Agent-Garrett.AppImage"
  end

  name "Agent Garrett"
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"

  caveats <<~EOS
    Quit Agent Garrett before changing installations. This app shares the
    Homebrew formula's profile in ~/.local/share/garrett/data. Hosted AI
    requires an active plan. Apple has not notarized the Mac application.
    macOS may prevent it from opening.
  EOS
end
