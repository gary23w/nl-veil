## Download Agent Garrett

[Choose an installer for your device](https://gary23w.github.io/agent-garrett/). To upgrade an existing installation, quit the app and use the same channel again. Sign in with your [Agent Garrett account](https://agent.garrettstimpson.ca/). Hosted AI requires an active plan. The desktop app can run tools and work with files on your computer.

### Windows

**[Get Garrett from Microsoft Store](https://apps.microsoft.com/detail/9MVQ78SK0CW6)** for automatic Store updates, including upgrades from nl-veil. You can also install the same Store product from a terminal.

```powershell
winget install --id 9MVQ78SK0CW6 --exact --source msstore
```

- Get standalone setup for [Windows x64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/Agent-Garrett-1.1.51-windows-x64-setup.exe) or [Windows ARM64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/Agent-Garrett-1.1.51-windows-arm64-setup.exe). The installers are unsigned and install for the current user. Neuron needs the matching [Microsoft Visual C++ v14 runtime](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist).
- [Scoop](https://github.com/gary23w/scoop-agent-garrett) installs a separate profile and the command `agent-garrett` on x64 and ARM64.
- For Chocolatey, download the [local package](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett.1.1.51.nupkg) into an empty folder. Run `choco install agent-garrett --version=1.1.51 --source=".;https://community.chocolatey.org/api/v2/"` there in PowerShell. It uses the same setup as the standalone installer. Choose a single update method.
- Portable ZIPs for [Windows x64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-v1.1.51-windows-x86_64.zip) and [Windows ARM64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-v1.1.51-windows-arm64.zip) include `garrett.exe` and its helper. Keep them together.

### Mac

Use [Homebrew](https://github.com/gary23w/homebrew-tap/blob/main/Formula/agent-garrett.rb) on Apple silicon or Intel, with macOS 13 or later.

```sh
brew install gary23w/tap/agent-garrett
agent-garrett
```

For an icon in Applications, run `brew install --cask gary23w/tap/agent-garrett-desktop`. The [universal Mac application](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/Agent-Garrett-1.1.51-universal-macos.zip) is locally signed for testing and has not been notarized by Apple. macOS may block it. Individual [Apple silicon](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-v1.1.51-macos-arm64.zip) and [Intel](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-v1.1.51-macos-x86_64.zip) archives are also available.

### Linux

**[Set up a signed Linux repository](https://github.com/gary23w/agent-garrett-linux#install)** for updates through APT, DNF, Zypper, pacman or Flatpak. The repositories support x86-64 and ARM64. The Arch package is called `agent-garrett-bin`. For standalone downloads, use the table below.

Use a desktop with OpenGL and X11 or XWayland. Native packages require glibc 2.35 or newer. Flatpak supplies its own runtime. Pick the package for your distribution and CPU.

| Format | x86-64 | ARM64 |
| --- | --- | --- |
| Ubuntu, Debian, Mint | [DEB](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett_1.1.51_amd64.deb) | [DEB](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett_1.1.51_arm64.deb) |
| Fedora, openSUSE | [RPM](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-1.1.51-2.x86_64.rpm) | [RPM](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-1.1.51-2.aarch64.rpm) |
| Arch | [pacman](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-bin-1.1.51-1-x86_64.pkg.tar.zst) | [pacman](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-bin-1.1.51-1-aarch64.pkg.tar.zst) |
| AppImage | [x86-64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/Agent-Garrett-1.1.51-x86_64.AppImage) | [ARM64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/Agent-Garrett-1.1.51-aarch64.AppImage) |
| Flatpak | [x86-64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/Agent-Garrett-1.1.51-x86_64.flatpak) | [ARM64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/Agent-Garrett-1.1.51-aarch64.flatpak) |
| Portable archive | [tar.gz](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-1.1.51-linux-x86_64.tar.gz) | [tar.gz](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-1.1.51-linux-arm64.tar.gz) |

RPM revision 2 resolves the shared libraries on Fedora and openSUSE. When installing an RPM directly, verify the [Linux release key](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/agent-garrett-linux.asc) with `gpg --show-keys --fingerprint agent-garrett-linux.asc`. The fingerprint is `E6A2 1C1C F0EB AA4E 35ED 1F69 12B6 DBA0 30A6 9177`. If it matches, use `sudo rpm --import agent-garrett-linux.asc` before installing.

Install downloaded system packages using `sudo apt install ./file.deb`, `sudo dnf install ./file.rpm`, `sudo zypper install ./file.rpm` or `sudo pacman -U ./file.pkg.tar.zst` with the actual filename. Open Agent Garrett from your applications menu or run `agent-garrett`. For AppImage, make the downloaded file executable and run it. For a portable tarball, extract the entire folder and launch `agent-garrett/bin/agent-garrett`.

[Homebrew](https://github.com/gary23w/homebrew-tap/blob/main/Formula/agent-garrett.rb) also supports Linux x86-64 and ARM64. Use `brew install gary23w/tap/agent-garrett` for the terminal command or `brew install --cask gary23w/tap/agent-garrett-desktop` for the AppImage with an applications menu entry.

For the [AM catalog](https://github.com/ivan-hc/AM), run `am -i agent-garrett` or `appman -i agent-garrett` on x86-64 or ARM64. Other package managers may also provide the `agent-garrett` command. Use one manager for routine updates.

For Nix with flakes enabled, run `nix profile install 'github:gary23w/agent-garrett?dir=packaging/dist/templates/nix'`.

For Flatpak updates, open the [publisher’s Flatpak reference](https://gary23w.github.io/agent-garrett-linux/agent-garrett.flatpakref) or follow the [install and migration instructions](https://github.com/gary23w/agent-garrett-linux#flatpak). To install a standalone Flatpak, run `flatpak install --user ./file.flatpak` with its actual filename. Launch with `flatpak run io.github.gary23w.AgentGarrett`. This sandbox has a separate profile and limited access to host files and tools.

### iPhone, iPad, Android and ChromeOS

[Install the web app](https://agent.garrettstimpson.ca/install). On iPhone or iPad, open the page in Safari, tap Share and choose Add to Home Screen. On Android or ChromeOS, use your browser's install option. The web dashboard and hosted chat work independently of the desktop's local tools.

### User install scripts

If you installed with a script, use the revised [Windows script](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/install.ps1) or [macOS and Linux script](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/install.sh). The [signed checksum list](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/SHA256SUMS-packages-v1.1.51-4.txt) includes both scripts. The short installer links on [the website](https://agent.garrettstimpson.ca/install) serve the current scripts. The original 1.1.51 scripts remain available as `install-previous-v1.1.51.ps1` and `install-previous-v1.1.51.sh` for compatibility testing. The Linux installer for 1.1.51 supports x86-64 and ARM64 with glibc 2.35 or newer. Update ARM64 and older Linux systems through the installer or a signed repository.

### Upgrading and verifying

- Back up the existing profile before switching methods. Windows Store, Setup, Scoop and portable installations each keep separate local profiles. Use the original channel to update. Switching installers does not automatically transfer local history.
- For an old nl-veil portable ZIP, follow the [profile migration instructions](https://github.com/gary23w/agent-garrett#moving-from-nl-veil) before removing the original folder.
- Linux system packages, AppImage, the Mac app and Homebrew use `~/.local/share/garrett/data` by default. Close the previous copy before switching. Raw ZIP builds keep their profile next to the executable.
- Compare your file with the [SHA-256 list](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/SHA256SUMS-packages-v1.1.51-4.txt). Check its [detached signature](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/SHA256SUMS-packages-v1.1.51-4.txt.asc) with the Linux release key above. This list covers the installers, scripts and revised RPMs.
- Choose the desktop downloads above for everyday use. Files beginning with `agent-garrett-update-` or `agent-garrett-server-` are separate components for the updater and server.
