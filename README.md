# Agent Garrett

The Agent Garrett desktop app. Sign in with your Agent Garrett account and work from your own computer:
chat, scheduled tasks and swarms run on Agent Garrett's hosted model, and the tools they call run on
your machine.

Website and accounts: <https://agent.garrettstimpson.ca>

## What it does

- **Chat.** A chat that can act: it runs shell commands and Python, reads and writes files in its
  working folder, and fetches web pages, all on your computer. The tools from your Agent Garrett
  account are available in the same chat.
- **Your web chats, here too.** Chats from the Agent Garrett web app appear in the app's chat list.
- **Tasks.** Give a prompt a schedule and the app runs it for you.
- **Swarms.** Several agents working one goal together. Swarms need the Max plan.
- **Your account in Settings.** Plan, usage, purchased credits and account settings are read from your
  account and can be changed from the app. Buying credits and changing plan open your billing page in
  the browser.
- **Browser link.** An optional browser extension (`extension/`) lets the app drive one background tab
  in your own browser, with your own logins.
- **Light and dark.** Two themes, the same two as the dashboard.

## How it runs

The app is one program, `agent-garrett`. It starts a local server bound to your computer and opens the
desktop window on top of it.

- **Sign-in** happens in your browser. The app never sees your password and holds no API key.
- **The model is hosted.** Every model request goes to Agent Garrett under your sign-in and counts
  against your plan's allowance and credits. There is no local or custom model.
- **Tools run locally.** The model decides what to do; your computer does it. Files a chat writes land
  in that chat's working folder.
- **An active plan is required.** Without one, or with the allowance and credits used up, the chat
  stops and says so, and Settings shows where to buy credits or change plan.

Models: `cyber-general-1` is the model every account uses. `cyber-advanced-2` is listed and is given
by application.

## Install

Windows users can get Garrett from the [Microsoft Store](https://apps.microsoft.com/detail/9MVQ78SK0CW6). The same listing delivers updates from nl-veil.

[Choose your download](https://gary23w.github.io/agent-garrett/) or see the [latest GitHub release](https://github.com/gary23w/agent-garrett/releases/latest).

- **Windows** — Use `winget install --id 9MVQ78SK0CW6 --exact --source msstore` for the same product. Standalone Setup, [Scoop](https://github.com/gary23w/scoop-agent-garrett), Chocolatey packages and portable ZIPs are available for x64 and ARM64.
- **Mac** — On macOS 13 or newer, run `brew install gary23w/tap/agent-garrett`, then `agent-garrett`. For an app in Applications, run `brew install --cask gary23w/tap/agent-garrett-desktop`. The universal Mac app works on Apple silicon and Intel. It is locally signed and macOS may block it because it lacks Apple notarization.
- **Linux** — Use the [signed repositories](https://github.com/gary23w/agent-garrett-linux#install) for updates through APT, DNF, Zypper, pacman or [Flatpak](https://gary23w.github.io/agent-garrett-linux/agent-garrett.flatpakref). Direct downloads include DEB, RPM, Arch, AppImage, Flatpak and tar.gz for x86-64 or ARM64. The AppImage is in the [AM and AppMan catalog](https://github.com/ivan-hc/AM) as `agent-garrett`. [Homebrew](https://github.com/gary23w/homebrew-tap#agent-garrett) and [Nix](packaging/dist/templates/nix/flake.nix) are also available. Native packages require glibc 2.35 or newer. Flatpak has isolated storage and limited access to host tools.
- **iPhone, iPad, Android and ChromeOS** — [Install the web app](https://agent.garrettstimpson.ca/install) for chat and the dashboard. Local tools run in the desktop app.

Close the running app before updating and keep using the same installer. Back up your profile before changing channels. Windows Store, Setup, Scoop, portable ZIPs and Flatpak keep separate profiles. Linux packages outside Flatpak, the Mac app and Homebrew use `~/.local/share/garrett/data` by default.

### Moving from nl-veil

For a Microsoft Store install, update Garrett through the existing Store listing. The package retains the nl-veil identity and Windows profile location. Avoid uninstalling the old Store app first.

For an unpacked nl-veil ZIP, quit all copies and back up the entire original folder. Its default profile is the `data` folder next to `veil` or `veil.exe`. The old source installer typically used `~/nl-veil/data` unless you selected a different location. Keep these files private. They may include sign-in details.

To carry a portable profile forward on the same computer, extract Agent Garrett into a new, empty folder. Before opening it, copy the complete old `data` directory beside the new `garrett` or `garrett.exe`. If the destination already has a profile, keep the copies separate. Do not merge database files. Open the new copy and check the history and settings you need before retiring the old one. For an existing custom profile, you can also set `NEURON_LOOPS_DATA` to the absolute path of a private working copy before starting the app.

### User install scripts

These scripts install Agent Garrett in your user account. They support Windows x64 and ARM64, Intel and Apple silicon Macs, and Linux x86-64 and ARM64 with glibc 2.35 or newer.

Check the [signed file list](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/SHA256SUMS-packages-v1.1.51-4.txt) and its [signature](https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/SHA256SUMS-packages-v1.1.51-4.txt.asc). Run the Windows installer in PowerShell.

```powershell
irm https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/install.ps1 | iex
```

Run the Mac or Linux installer in a terminal.

```sh
curl -fsSL https://github.com/gary23w/agent-garrett/releases/download/v1.1.51/install.sh | GARRETT_VERSION=v1.1.51 sh
```

The installer verifies the downloaded package, adds **Agent Garrett** to your applications and provides a `garrett` command. Run the same script with `GARRETT_UNINSTALL=1` set to remove it. For Linux ARM64 and x64 systems running glibc 2.35–2.38, use a current installer for each new release or the [signed repositories](https://github.com/gary23w/agent-garrett-linux#install) for package manager updates.

You can also download a zip from the
[latest release](https://github.com/gary23w/agent-garrett/releases/latest), unpack it, and run `garrett`.

Then choose **Sign in with Agent Garrett** in Settings.

## Build from source

You need [Zig 0.16](https://ziglang.org/download/).

```sh
zig build                 # the app: server and desktop window in one program
zig build -Dapp=false     # the server alone
zig build test            # the server's tests
```

The program is written to `zig-out/bin/`. Before sending a change, run the full check:

```sh
sh scripts/check.sh --full    # macOS / Linux
scripts\check.ps1 -Full       # Windows
```

## Layout

| Path | What is there |
|---|---|
| `src/` | The server: sign-in, the model relay, chat, tasks, swarms, tools |
| `desk/` | The desktop window |
| `extension/` | The browser link extension |
| `web/` | The local web console's files |
| `packaging/` | Store packaging |
| `scripts/` | Build, check and release scripts |
| `vendor/` | Vendored dependencies |

## License

MIT. See [LICENSE](LICENSE).

The project this app grew from is kept on the `legacy` branch.
