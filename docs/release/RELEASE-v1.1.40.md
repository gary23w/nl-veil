# the veil v1.1.40

A long chat keeps track of what your message points at, and a new request is no longer answered with the previous turn's plan.

- **The planner sees the conversation.** Before a multi-step turn, the veil surveys the work and plans it. Those two passes used to see only your message and the list of files the chat had written, so a message that points back, such as "I fixed it, publish it", could be planned against the wrong file. They now also get the last few messages of the conversation, without the engine's own plan notes.
- **A new request gets its own plan.** A turn that stopped early used to leave its plan unfinished, and the next message resumed that plan whatever it asked for. Now an unfinished plan resumes only on a short go-ahead such as "finish", "go for it" or "ship it". Any other message, a correction like "not that one" included, sets the old plan aside and is planned or answered on its own.

## Limits

- A go-ahead is recognised by its words: a short message with one of a few phrases in it and no "no", "not" or "instead". A go-ahead worded another way starts a fresh plan, made from the recent conversation.
- The planner sees at most the last six messages, 500 bytes of each.
- Covered by the test suites. Not yet measured on a live chat.

## Install or update

Use **Settings → Updates → App updates → Update & restart** in an existing portable installation, or choose your platform on the [download page](https://veil.garrettstimpson.ca/#get). The Desk and local web app update together. Website chat runs directly from the site.
