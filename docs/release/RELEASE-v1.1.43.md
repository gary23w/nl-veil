# the veil v1.1.43

The auto-loop no longer just ends when it has to wait or when its turn runs out of budget: it hands the work to a later turn in the same conversation, which picks it up where it stopped.

- **The auto-loop can wait.** When the next step depends on something outside the conversation (a CI run, a deploy, a build somewhere else), the auto-loop can now answer that it should wait a set time and what to do then. The turn ends with a note saying so, and when the time comes the same conversation carries on with that step, with the auto-loop on as before.
- **A turn that runs out of budget hands off instead of dying.** When an auto-loop turn stops at its spend ceiling or at its Workers AI input budget, the limit still ends that turn exactly where it did. The work now resumes a minute later in a new turn with a fresh budget, so a long task on a budget-limited model keeps going instead of waiting for you to type "continue".
- **Every turn on Workers AI now has an input budget.** A turn stops before sending another Workers AI request once the requests it has sent add up to 1.5 MB of input, counting retries, and says so in the chat. `NL_WORKERS_AI_TURN_BYTES` sets the budget in bytes; `0` turns it off.
- **Handoffs are bounded.** One task may hand off at most 8 times in a row before it stops and waits for you. Any message you send cancels a pending resume, and a `/loop` watch you started yourself is never replaced by one.
- **`/loop` shows a pending resume.** `/loop` reports it as an auto-loop resume, `/loop stop` cancels it and `/loop now` sends it at once.
- **Smoother arrows in the Desk.** The arrows that hide and show the side panels, open dropdowns, step through pickers and expand rows are drawn as smooth carets instead of jagged lines and text characters, and a dropdown's arrow points up while its list is open.
- **Scrollbars stay out of the way.** Every scrollbar in the Desk is now almost fully transparent at rest and firms up only under the cursor or while dragged, so it no longer fogs the chat beside it.

## Limits

- Checked on a local server with a scripted stand-in model: a wait handed off and resumed a minute later, a turn stopped at its spend ceiling handed off and resumed, and a message typed while a resume was pending cancelled it. It has not yet been run against a real model, and the Workers AI budget stop itself was not reached in that check; it uses the same handoff as the spend ceiling.
- Handoffs work in the admin account's conversations only, as `/loop` does, and never from inside a scheduled task.
- A resumed turn runs its tools on the server, as `/loop` checks and scheduled tasks do, even when the conversation was started from the Desk.

## Install or update

Use **Settings → Updates → App updates → Update & restart** in an existing portable installation, or choose your platform on the [download page](https://veil.garrettstimpson.ca/#get). The Desk and local web app update together. Website chat runs directly from the site.
