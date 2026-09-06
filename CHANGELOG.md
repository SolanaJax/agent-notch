# Changelog

## Unreleased

- A top-edge placement. The rings run side by side in a bar centred at the top of the screen. On a MacBook the bar is anchored at the very top so it grows out of the display's own notch: it is never narrower than the notch, keeps its rings below the notch's band, and at rest it is the notch, with a thin strip below it that wakes it. Cards and notices open below the bar with their tails pointing up. On a display without a notch the bar hangs from the menu bar.

- Cursor is a provider. Cursor writes no transcripts, so its sessions come from the editor's own store: a chat is working while its run flag is set and waiting for you while it is blocked on an action or a plan, both read live through the store's write-ahead log, and each chat is named by its workspace's folder. Usage comes from the endpoint Cursor's dashboard reads, sent the session the editor holds, so the account read is always the one signed in there. Cursor is tracked by default only where it is installed; a provider's tracking switch is now unset until you choose, and a provider nobody has installed puts no empty ring on the notch.

- Codex's own thread index names the rollouts worth reading. A person's own threads are listed newest first, and archived threads and subagents' rollouts are never opened. On one machine that was 11 files out of 269, all of which the tree walk used to stat on every scan. Files written today and yesterday are still checked for a thread the index has not recorded yet.

- Claude's session registry is checked against the process's start time. A pid the table lists is trusted only when the kernel says the process started within five minutes of the registry's record, so a pid the system handed on to an unrelated process no longer claims a session. Two Claude sessions in one folder are now two rows on the card, and a transcript with no process is no longer listed beside a live one in its folder.

- An endpoint that answers 429 pauses that account for a minute, doubling per repeat and capped at fifteen minutes, with `Retry-After` honoured as a floor. The pause survives a relaunch, so rebuilding and rerunning during a limit no longer keeps it alive. An account that produced no numbers this round keeps its last meters beside the accounts that did, instead of one login's expired token blanking the other's numbers.

- Claude Code's keychain item is asked when it last changed before it is read, a query that raises no access dialog. An unchanged item is never re-read: a live copy is served, and an expired one is reported expired from the stamp alone, so an expired token is no longer re-read on every retry until the CLI rotates it. The refreshed token is picked up within one refresh of the CLI writing it.

- Waking from sleep refreshes the scan, the window list and the meters at once.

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
