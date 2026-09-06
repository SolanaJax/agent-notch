# Architecture

Agent Notch has three targets. `AgentNotchCore` is a library with no AppKit or SwiftUI: it finds transcripts, folds them into sessions, checks the evidence on disk and in the process table, and fetches quota. `AgentNotch` is the overlay app. `agentnotch-selftest` runs the core against fixtures.

## Providers

A provider is one type conforming to `ProviderPlugin`, in its own folder under `Sources/AgentNotchCore/Providers/`. It supplies its accounts, transcript roots, a `TranscriptFolder` that turns one transcript into an `AgentSession`, an optional `settle` step that checks background work on disk, and credential and usage functions. A provider whose state is not a transcript, Cursor's editor store for one, produces its sessions itself through `sessions(for:context:)` and gives the scanner nothing to walk; one with an index of its own, Codex, names the transcripts worth reading through `transcriptCandidates` instead of having its tree walked. A provider also says whether its tool is installed, which decides whether it is tracked until the person chooses. The registry lists the built-in providers in notch order. The app never names a provider: rings, cards, colours and glyphs all come from the plugin. See [providers.md](providers.md).

## Scanning

Transcript changes arrive through FSEvents, coalesced at 400 ms, and are parsed incrementally: a file is read in full once (a 64 KB head and a 768 KB tail for large files), then only the bytes it gained. Each file's fold state is cached with its size and modification date. Codex's own thread index, `state_<n>.sqlite` in its home, names the rollouts worth reading: a person's own threads, newest first, with archived threads and subagents' rollouts never opened. On one machine that was 11 files out of 269, every one of which the tree walk used to stat on every scan. The files written today and yesterday are still checked, for a thread the index has not recorded yet; without an index, or when it cannot be opened, the tree is walked as before. Databases another application owns are opened read-only, `mode=ro` first so the write-ahead log is seen, `immutable=1` second for a database whose owner has quit and checkpointed. A 20-second timer backs up the watcher and breaks any scan that stalls. Window enumeration through Accessibility is cached for five seconds; the process table is read on every scan, which costs about ten milliseconds. The snapshot publishes only when something the views draw has changed.

Idle cost is under 1% CPU. With several sessions writing at once it stays around 1 to 3%.

## Session state

Claude writes no lifecycle events, so state is reconstructed from evidence rather than guessed from a timer. Codex is simpler: it writes `task_started` and `task_complete`. Cursor is the editor's own word: a composer row carries `unfinishedRunAt` while a run is in flight and `hasBlockingPendingActions` or `hasPendingPlan` while it waits on the person, both read live through the store's write-ahead log. A run is trusted past `quietTurn`, and `agentSilence` still caps a flag a crash left behind.

A Claude session is **working** while any of these hold:

- **An open tool call.** Every `tool_use` carries an id and its `tool_result` carries it back. Issued minus resolved is exactly the set of calls the main loop is blocked inside, however long the transcript then stays silent.
- **A subagent still writing.** The harness writes `agent-<id>.meta.json` beside every subagent transcript, naming the `toolUseId` that spawned it. An open call is matched to its agent through that file, with no wording to parse, and the agent's own transcript shows whether it is still running.
- **A background agent or command still running.** An async agent is followed through its transcript; a background command through its output file, which the harness closes with `[exited with code N]` or `[killed]`.
- **A compaction in progress.** Compaction writes nothing to the transcript while it runs; the queue log is the only live trace. A prompt queued with no conversation record after it is work still in flight.
- **Recent activity.** A turn with nothing outstanding stays working for `quietTurn` (15 minutes) after its last record.

A session is **waiting for you** when the main loop, or one of its subagents, is inside a call that has no agent behind it, has been open longer than the attention threshold for that call, and has no command running underneath it. The subagent case was measured after the fact: a background agent's `Bash` call sat unanswered for 30 minutes at a permission prompt while the session read as working, because agents were judged only as "still writing" or "finished". The probe now reads the newest unanswered call from each agent transcript; a call that delegates to another agent counts as work. A transcript cannot tell a long command from a prompt: both are one open `Bash` call. The process table can. The Bash tool runs its command as a shell child of the session's agent process, and a prompt has no child because nothing was approved. So an open call with a shell child is work, and one without is a question, a permission prompt, or a plan awaiting approval.

That reading is only as good as the moment it is taken, so three rules keep a glance from becoming a false alarm.

- **The threshold depends on the call.** A call the table can watch, `Bash` and its kin, and a call that is a question by name, `AskUserQuestion` and `ExitPlanMode`, are judged after `attentionAfter` (60 seconds). Every other call is judged after `attentionAfterQuiet` (180 seconds), because nothing can contradict it: no shell ever appears for a `Read` or a `Write`, so a long one is indistinguishable from a prompt except by how long it takes.
- **A command counts as running for `executingGrace` (20 seconds) after its shell was last seen.** A shell exits before its output reaches the transcript, and a scan landing in that gap sees an open call and no shell, which is exactly the shape of a prompt.
- **A notice needs the state twice.** The scanner reports waiting on a single scan; the notice waits for the same call to still be waiting on the next one, and is withdrawn if the session goes back to work before the notice's time is up.

These were added after a run of the network test in a real session raised "needs your input" while the command was running normally.

A session becomes **idle** on an explicit end: `end_turn` and the other final stop reasons, or the boundary that closes a compaction. That transition is what shows the finished notice. A session that merely times out shows no notice.

Several `user` records are not turns the user started: the compaction summary, the caveat above it, and a slash command's captured stdout. Reading one as a prompt is what once left a session pinned to "working" after compaction finished. Records are also not strictly ordered in the file, so state comes from the newest record that carries one, and a finishing record wins a tie.

## The process table

Every session runs its own `claude` or `codex` process. A process is recognised by its invoked name or its executable's name, or, for `node`, by the script it runs, so the native installer's versioned binary, an npm install, and an editor extension's bundled binary all count. The table, read through libproc, records each one's working directory, parent process, controlling tty, whether a shell child is running under it, and the account home from its environment (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, read through `sysctl KERN_PROCARGS2`, which needs no permission for the user's own processes).

Rules, applied to a session the transcript judged as not idle:

- No process for the provider at all: nothing is running; the session is idle.
- A process in the session's workspace, or a folder above or below it: alive. A shell child under it turns a waiting session back into a working one.
- Every process has a workspace directory and none matches: dead.
- Some process has no workspace directory (`/`, or the home folder): the table cannot say which workspace it serves, so the session is left as the transcript judged it. The Codex extension's `codex app-server` runs this way.

Path comparisons are on boundaries, so `acme` never matches `acme-two`. If the table cannot be read, nothing changes.

Claude Code also writes `<home>/sessions/<pid>.json` for every running session, naming its session id, working directory, and the moment it registered. That gives an exact link from a transcript to its process, so two sessions in one folder, an editor and a terminal for instance, are told apart and each is judged by its own process. Files of exited processes linger and are ignored because their pid is not in the table; a pid the table does list is accepted only when the kernel's start time for it is within `registryStartTolerance` (5 minutes) of the record's own, because the system hands a pid on to its next process and the file says nothing about that. The file carries no state: it says which process, never what it is doing. With exact pids, two sessions in one folder are two rows on the card, and a transcript with no process is not listed beside a live one in its folder.

The account home from the process is how a live session is attributed to a login. The login's own project list in `.claude.json` covers sessions whose process has exited. The full order, and the setups it supports, are in [logins.md](logins.md).

## Sources

The parser records where a session started instead of filtering. Claude's `entrypoint` is `claude-vscode` for the extension (anything containing `vscode`, `jetbrains`, `cursor` or `ide` counts as an editor) and `cli` for a terminal; `sdk-cli` and anything unrecognised is `unknown`. Codex's `session_meta` carries `source` and `originator`. Settings choose which sources are shown. Rows are deduplicated by workspace and source, so an editor session and a terminal session in the same folder are two rows.

## Placement

The notch has four placements, chosen in Settings. On the left or right edge it is a slab with one ring per provider, revealed on hover, with cards opening beside it and their tails pointing at the ring. On the top edge it is a bar centred on the screen with the rings side by side; on a display with a notch of its own the bar is anchored at the very top of the screen so it grows out of that notch, is never narrower than the notch plus a corner each side, keeps its rings below the notch's band (which is a hole, not a surface), and at rest is the notch itself plus a thin strip below it that wakes it. On a display without a notch the bar hangs from the menu bar. Cards and notices open below the bar with their tails pointing up. In the menu bar it is one status item per provider hosting the ring at 16 points with the session-window percentage beside it, or two half arcs and two numbers when there are exactly two logins; a click opens the card below the item with its tail pointing up, a right click opens the controls, and a click anywhere else closes the card. Notices follow the placement: beside the notch on a side edge, below the bar on the top edge, under the provider's item in the menu bar. All four share the views, the state model, and the settings; only `OverlayController` positions differ.

## Windows

A session is matched to a window by document URL, then by title segment, for every running application on the known-apps list. Focusing tries the matched window, then the terminal tab by tty, then the application that owns the agent process found by walking parent pids, then the default terminal from settings. See [windows.md](windows.md).

## Measurements behind the thresholds

All from one machine, over its own sessions, in mid 2026. They are the reason for the defaults in `StateThresholds`; change them only with a new sample.

| Threshold | Default | Sample |
|---|---|---|
| `agentSilence` | 45 min | 262 subagent runs: median 6.7 min, a fifth longer than 15, longest 102. Worst silence mid-run 28 min at the 99th percentile. Fifteen minutes cut off live agents. |
| `attentionAfter` | 60 s | 15,744 shell calls over a week: median 2.8 s, but 1,064 ran past a minute and 301 past three. Duration alone decides nothing here, so the process table does the deciding and the threshold only says when to start asking it. |
| `attentionAfterQuiet` | 180 s | The same week, for calls the table cannot watch: `WebFetch` never passed 39 s and `WebSearch` never 17 s; the longest non-prompt call of any kind took 136 s; every `Read`, `Edit` or `Write` past three minutes was a prompt. |
| `executingGrace` | 20 s | Covers the gap between a command's shell exiting and its result reaching the transcript. |
| `commandHold` | 60 min | A judgement, not a sample: commands can stay silent for a long time and still be running, and an hour covered every long build seen. |
| `commandAbandoned` | 10 min | A judgement: output files the harness never closed held sessions busy for the whole hold, and ten minutes of main-loop activity past a command's last output was never a command still being waited on. |
| `quietTurn`, `settledWindow`, `pendingCallHorizon` | 15 min, 2 min, 3 h | Judgements with margin over the measured cases: parallel tool results arrive within seconds of each other; the longest subagent run was 102 minutes. |
| `registryStartTolerance` | 5 min | A judgement: the harness registers a session within seconds of its process starting, and a pid is handed on only after its first process has exited, so a start time further off belongs to another process. |
| Rate-limit pause | 1 min, doubling, 15 min cap | A judgement: a minute outlasts any burst of refreshes this app makes, and a quarter of an hour is far shorter than the windows being metered. |
| Command exit markers | | 248 output files: 55 `[exited with code`, 5 `[killed]`. |
| Sidecar coverage | | 525 agent transcripts, 525 `.meta.json` sidecars. |
| Queue notices | | On one session, 63 of 79 task notifications were consumed from the queue and never became a conversation record. |
| Text record without stop reason | | Followed by a tool call 233 times out of 243, so on its own it says nothing about being done. |

The waiting state was measured on `AskUserQuestion` in sessions that ran in auto mode. Permission prompts use the same mechanism, an open call with no shell child, but were not in the sample.

## Quota

Claude's local usage cache in `.claude.json` is not refreshed by current builds, so the numbers come from `api.anthropic.com/api/oauth/usage`, once per login, and Codex's from `chatgpt.com/backend-api/wham/usage`. Refreshes run at most every `usageRefresh` (5 minutes), and within about thirty seconds of a session finishing. The last good numbers stay on screen through a failed refresh; only the explanation under them changes. They are persisted to `live-usage.json`, numbers and a fetch time only, and restored at launch if under an hour old, so a restart never touches the keychain.

Both endpoints report the five-hour session window and the weekly window, and Claude adds model-scoped weekly windows. Cursor's endpoint, `cursor.com/api/usage-summary`, reports the billing cycle's included usage as a percentage, which is its one window. The notch ring shows the session window, the one that decides whether you can keep working right now.

An endpoint that answers 429 puts that one account on a pause: a minute, doubling for each 429 in a row, capped at fifteen minutes, with the endpoint's `Retry-After` honoured as a floor and, up to an hour, as a ceiling of its own, and never as the whole answer, because a `Retry-After: 0` obeyed literally would be no pause at all. The pause survives a relaunch in `live-usage.json`. An account that produced no numbers this round, whether held, refused, expired or unreachable, keeps its last meters beside the accounts that did answer, instead of one login's failure blanking the other's numbers. **Refresh usage now** clears every credential backoff but not a pause; the card says when the next try is. Waking from sleep refreshes the scan, the window list and the meters at once, since that is the one moment all three are certain to be stale.

Claude Code's keychain item is not read to find out whether it has changed. Its modification date is asked for instead, a query that touches no data and raises no access dialog, and the copy this app keeps records the date it was taken at. An unchanged item is never re-read: a live copy is served, and an expired one is reported expired from the stamp alone, instead of being re-read on every retry until the CLI rotates it, which can be hours. The item is read again only when its date has moved, which is when Claude Code has rotated the token, and then the refreshed token is picked up within one refresh.

## Context

Claude does not record a model's context window, so a hand-kept table maps model id substrings to window sizes, with 200k as the default and 1M for the current large models. The table is bundled, overridable by a file, and overridable in Settings. One guard limits the damage of a stale table: a session that has used more than 200k tokens is shown against a 1M window, since nothing fits more than its window. The meter is marked *estimate* for that reason.
