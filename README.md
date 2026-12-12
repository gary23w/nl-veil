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

Windows: get it from the [Microsoft Store](https://apps.microsoft.com/detail/9MVQ78SK0CW6), or install it
with PowerShell:

```powershell
irm https://github.com/gary23w/agent-garrett/releases/latest/download/install.ps1 | iex
```

macOS and Linux:

```sh
curl -fsSL https://github.com/gary23w/agent-garrett/releases/latest/download/install.sh | sh
```

The installer downloads the latest release for your computer, checks it against the release's checksum
list, and installs it for your user account: an **Agent Garrett** entry in your apps and a `garrett`
command. Run the same script with `GARRETT_UNINSTALL=1` set to remove it.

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
