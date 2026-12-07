# the veil v1.1.41

The console under the chat is a real terminal now, running the shell you already use, and the chat's side panel keeps its text inside its own borders.

- **A terminal instead of a text box.** The console lays its output on a character grid as wide as the pane. Long lines wrap at the pane's edge, where they used to be cut into fixed slices, and error output shows in red. The prompt sits on the last line with the command you are typing, as in a terminal window, and in PowerShell that line is coloured the way PowerShell colours it.
- **Tables fit the pane.** PowerShell formats its tables and lists for the pane's width, never narrower than 80 columns, so a `dir` keeps every column. A wider row wraps instead of being padded out to 120 columns with blank rows between.
- **Terminal keys.** Tab and Shift+Tab complete file and folder names. Ctrl+C copies a selection, stops a running command, or cancels the line. Ctrl+L clears the screen, Esc clears the line, and PageUp and PageDown scroll. Drag to select; right-click copies a selection, or pastes when nothing is selected, as a Windows console does.
- **Your own shell.** On Windows the You tab runs Windows PowerShell, or PowerShell 7, or Command Prompt on a machine without either. On macOS and Linux it runs your login shell from `$SHELL` (zsh, bash, fish and others), or `/bin/sh` when that is not set, and tells it the pane's width in `COLUMNS`. The prompt, Tab completion and quoting follow that shell's own conventions. The Veil tab, where the AI runs commands, keeps its own shell.
- **Side panel text stays inside its panel.** When the console is dragged taller, the Activity, Tasks and Memory text wraps to the panel's width and stops at its edge instead of running over the console.
- **No logo in a new chat.** The emblem above an empty chat's heading is gone.

## Limits

- Covered by the test suites, which run Windows PowerShell on Windows and `/bin/sh` on Linux, and checked on a Windows Desk with Windows PowerShell. PowerShell 7, Command Prompt as the You shell, zsh, fish and macOS were not tried on a real machine.
- The keys and the mouse were not tried by hand. Tab completion's matching and quoting rules are covered by the test suite.
- Each command still runs in a fresh shell: `cd` carries over, but variables set by an earlier command do not. bash and zsh run commands without their interactive startup files (`.bashrc`, `.zshrc`), so aliases defined there are not available. PowerShell runs without your profile, as before.
- Only PowerShell's typed line is coloured. Other shells show it plain, as they do out of the box.

## Install or update

Use **Settings → Updates → App updates → Update & restart** in an existing portable installation, or choose your platform on the [download page](https://veil.garrettstimpson.ca/#get). The Desk and local web app update together. Website chat runs directly from the site.
