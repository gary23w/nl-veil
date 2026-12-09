# the veil v1.1.42

A chat can now keep watch: `/loop` sends the same request into the same conversation again and again, on a schedule you set or one it sets for itself, and stops on its own when there is nothing left to watch.

- **`/loop 5m check the deploy`** repeats the request about every 5 minutes in the conversation where you typed it, so each check can read what the earlier ones found. The interval can be written `5m`, `every 5m`, `every 30 minutes`, `2h` or `1d`; anything under a minute rounds up to one minute.
- **Leave the interval out and the loop paces itself.** It starts at 5 minutes. When the AI says how long until another look is worth taking, that is the next wait. Otherwise each check in a row that finds nothing new doubles the wait, up to 2 h 40 min, and the first check that finds a change brings it back to 5 minutes. An interval you set yourself is always kept as you set it.
- **It stops on its own.** Every check ends with one line saying whether anything changed, nothing did, or the watch is done. `--until <condition>` ends the loop once a check shows the condition is met. `--max N` caps the number of checks, and `--for 2h` sets how long the loop lives (seven days unless you say otherwise). Three checks in a row that get no answer pause the loop, and each of them doubles the wait before the next.
- **It keeps running without the window.** The loop is kept by the server, so it carries on with the Desk or the browser closed, and after a restart it picks up where it was: one check for the time it was down, never a burst.
- **Checks never overlap.** A check is not sent while the conversation already has a turn running, yours or the previous check's.
- **Manage it from the chat.** `/loop` shows its status, `/loop stop` ends it, `/loop resume` continues a stopped or paused loop, `/loop now` checks at once, and `/loop every 10m` or `/loop every auto` changes the pace of a running loop.

## Limits

- Checked on a local server with a scripted stand-in model: a loop ending on its condition, a self-paced loop following the requested wait, a loop pausing after three failed checks, stop, resume, now, status, and a loop carrying on across a server restart. It has not yet been run against a real model.
- Only the admin account can start a loop, as with scheduled tasks.
- While a check is running, a `/loop stop` message is refused like any second message; press Stop first, or send it between checks.
- A loop's checks run their tools on the server, as scheduled tasks do, even when the loop was started from the Desk.
- A loop that ends or pauses on its own does so quietly; `/loop` says why.
- The Desk shows the loop's commands and checks as ordinary chat messages; it has no loop panel yet.

## Install or update

Use **Settings → Updates → App updates → Update & restart** in an existing portable installation, or choose your platform on the [download page](https://veil.garrettstimpson.ca/#get). The Desk and local web app update together. Website chat runs directly from the site.
