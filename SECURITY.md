# Security

Agent Notch reads local files and the process table, and makes two kinds of network request. This page lists all of it.

## What is read

| Source | Used for |
|---|---|
| `~/.claude*/projects/**/*.jsonl` and any extra Claude home from settings | Claude sessions: state, model, context, git branch, open tool calls |
| `<session>/subagents/agent-*.jsonl` and `.meta.json` | Whether a subagent is still running, and which call spawned it |
| `/tmp/claude-<uid>/**/tasks/*.output` | Whether a background command has exited |
| `~/.codex/sessions/**/*.jsonl` (or `$CODEX_HOME`) | Codex sessions: state, context, rate limits |
| `~/.claude.json` for the default home, `<home>/.claude.json` for the others | Login discovery, project attribution, stale quota fallback |
| `<home>/sessions/*.json` | Which process runs which session |
| The process table, through libproc and `sysctl` | Which agent processes run, their working directory, their controlling tty, `CLAUDE_CONFIG_DIR` / `CODEX_HOME` from their environment, and for `node` processes the script argument, to recognise an npm install |
| Window titles and document URLs of listed editors and terminals, through Accessibility | Matching a session to a window |
| `<home>/.credentials.json`, if a login keeps its token in a file | Claude token |
| Keychain item `Claude Code-credentials[-hash]` | Claude token, read once per token lifetime, silently first |
| `~/.codex/auth.json`, or keychain item `Codex Auth` if the file is missing (read silently) | Codex token |
| This app's own environment | `CODEX_HOME`, to find the Codex home |

Transcripts are read in bounded slices. What is kept and shown is metadata: the workspace folder name, the model id, the git branch, token counts, timestamps, and tool call ids. Message content is never rendered, persisted, or sent anywhere. Process environments are read only for agent processes; the whole environment block comes back from the kernel and one variable is kept from it.

## What leaves the machine

- `GET https://api.anthropic.com/api/oauth/usage`, once per Claude login, with that login's token.
- `GET https://chatgpt.com/backend-api/wham/usage`, with the Codex token.

Both are the requests the vendors' own CLIs make. Refreshes run at most every five minutes by default, and within about thirty seconds of a session finishing. Nothing else is sent.

## What is written

- `~/Library/Application Support/AgentNotch/settings.json` and `live-usage.json` (quota numbers and a fetch time, no tokens).
- A keychain item the app owns, `AgentNotch-credentials-<hash>`, holding a copy of each Claude token so the keychain prompt is a one-time event. That copy is the only keychain item the app ever writes or deletes.
- When you ask it to, a new empty directory for a Claude login.

Tokens are never refreshed and never written back to the vendor's items. Refresh tokens rotate, and refreshing one without writing it back would sign you out of your own CLI. An expired token is reported as expired.

## Reporting a problem

For anything involving a token, use GitHub's private vulnerability reporting on the repository's Security tab rather than a public issue. For everything else, open an issue describing what you saw. Do not paste a token or a transcript; describe the shape of the data instead.
