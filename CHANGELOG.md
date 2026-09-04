# Changelog

## Unreleased

- A `codex exec` run is no longer counted as a terminal session. It is a one-shot headless run, usually started by another agent, with no window or tab to focus, and it reports `thread_source: user` so the subagent filter keeps it. It showed as a second row on a workspace where only the extension session was open. Headless runs now classify as `unknown`, which is off the card unless you turn it on.

- An idle session now leaves the card once it has been silent for `openSessionHorizon` (default 8 hours). Sessions that had ended days earlier were still listed as open, because a finished Codex extension session is indistinguishable from a live one in the process table: its server runs from `/`, so no workspace can be attributed to it. A session that is working, or waiting for you, is still listed however old it is.

## 1.0.0

First public release.

- Notch on the left or right screen edge, or one item per provider in the menu bar.
- Claude Code and Codex providers, with a plugin protocol for adding more.
- Several Claude logins, each with its own quota rings, and a guided flow for creating one.
- Terminal and editor sessions, with click-to-focus of the exact window or terminal tab.
- Session state from transcripts, process table, and harness session files: working, waiting for input, idle.
- Notices when a run finishes or stops for input.
- Settings window, with every value also in `settings.json`.
