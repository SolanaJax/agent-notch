<img src="App/Icon-1024.png" width="112" align="right" alt="Agent Notch icon">

# Agent Notch

Agent Notch is a native macOS overlay that shows what your coding agents are doing. A thin notch sits on one screen edge, a bar hangs from the top of the screen (on a MacBook it grows out of the display's own notch), or one item per provider sits in the menu bar. Hover the notch, or look at the menu bar items, to see one ring per provider: subscription quota on the outside, a white arc spinning inside while an agent works, an amber arc holding still when one has stopped to ask you something. Hover a ring for a card with every quota window, where each is heading ("Lasts until reset", "Runs out in 1h 20m"), and every open session with its state, model, and context pressure. Its **Running sessions** row lists the Claude Code sessions it tracks whose process is still running, including chats an editor switched away from, and ends the ones you no longer need. When a run finishes, ends with an error, or stops for your input, a small notice appears; click it to jump to that window or terminal tab. A limit on pace to run out before it resets raises one notice per window.

It tracks **Claude Code**, **Codex** and **Cursor**, whether they run in a terminal or in an editor extension, and any number of logins per provider, each with its own quota, its own meters, and its own label on every session. Other providers can be added in code; see [docs/providers.md](docs/providers.md).

It runs as an accessory app with no Dock icon. The notch sits on the left, right or top edge, or, if you prefer, becomes one small menu bar item per provider. macOS 14 or newer.

## Requirements

- macOS 14 or newer and a Swift 6 toolchain: the Command Line Tools from Xcode 16 or newer (`xcode-select --install`). Full Xcode is not needed. The package has no dependencies.
- Claude Code, Codex, or Cursor installed and signed in, from the CLI or an editor extension. Cursor is tracked by default only where it is installed; Settings can turn any provider on or off.

Building against the macOS 26 SDK gives the Liquid Glass surfaces; an older SDK builds a material fallback with the same layout. Either way the app runs on macOS 14 and newer.

## Install

Build it yourself. The signing identity is local, so a copied `.app` is blocked by Gatekeeper and its permission grants do not transfer; see [docs/signing.md](docs/signing.md).

```sh
git clone https://github.com/SolanaJax/agent-notch.git && cd agent-notch
./scripts/setup-signing.sh   # once: a local signing identity in its own keychain, see docs/signing.md
./scripts/self-test.sh       # framework-free checks, no Xcode needed
./scripts/build-app.sh       # builds and signs dist/AgentNotch.app
open dist/AgentNotch.app
```

On the first launch the notch slides out on its edge with a callout pointing at it. Hover the notch, or click the callout, and it retracts; from then on it hides until the pointer reaches the edge.

Nothing is asked at launch. The notch, quota, and sessions work with no permissions at all, because everything it reads belongs to you already. Claude is the one exception for quota: its limits show once you turn on the status line for a login, or **Ask Anthropic for Claude usage**, both in **Settings → Extras**. Two optional permissions refine it, each requested once and only when you use the feature:

1. **Accessibility.** Hover a ring: the card offers an *Enable window access* row. Click it and macOS asks. It lets the app read window titles so a session is matched to the exact window and raised on click. Without it, a click activates the owning application instead, and the first such click shows the system prompt.
2. **Automation**, when you first click a session running in Terminal or iTerm2. It selects the exact tab. Decline it and the click activates the terminal instead.

Keychain dialogs should not appear; tokens are read silently first, then the same way the CLIs read them. No Claude token is read unless **Ask Anthropic for Claude usage** is on. With it on, a dialog can only appear for a Claude login if every silent path fails. If one does, click **Always Allow** once and see [docs/signing.md](docs/signing.md).

## Settings

Right-click the notch or a menu bar item, or click the gear on a card, for **Settings…**. Everything a person might want to change is there: which providers to track, whether to show terminal or editor sessions, Claude logins (with a guided flow for creating another one), where the notch lives (left edge, right edge, top edge, or menu bar), notices, launch at login, editors and terminals, and the model context table. Settings are plain JSON at `~/Library/Application Support/AgentNotch/settings.json`; every key is documented in [docs/settings.md](docs/settings.md). With every provider off in menu bar mode nothing is left on screen to click; open Agent Notch again, from Finder or Spotlight, and Settings opens.

The same right-click menu has **Refresh usage now**. A card's header has a **pin**, which keeps the notch (or, in the menu bar, the card) open, and a **detach** button, which moves the cards into a floating window that stays above the editor without taking focus; that window has one toggle per provider.

## Two accounts, side by side

Claude Code keeps one login per config directory, so a work account and a personal one can run at the same time instead of taking turns through `/login`. Each keeps its own subscription, its own default model, and its own `CLAUDE.md`, commands, and skills.

Wire each login into a VS Code profile and a window becomes an account: a coloured title bar saying which one, the Claude Code panel and the window's terminal both on that login, and no switching or checking. Agent Notch never merges their meters. The notch splits into one half ring per login, the card carries a block of meters per login, and every session row is labelled with the login it belongs to, so a glance answers both "which account is this" and "how much is left on each".

The full setup, for VS Code, terminals, other editors, and per-project switching with direnv, is in [docs/logins.md](docs/logins.md).

## How it decides what a session is doing

By default Claude is read without touching its settings, so state is reconstructed from evidence: open tool calls, subagent transcripts, command output files, the harness's queue log, and the process table. A session is **working** while any of those shows work in progress, **waiting for you** when the main loop is inside a call that nothing is answering, and **idle** on an explicit end. Codex writes `task_started` and `task_complete`. Cursor keeps a running flag and a blocked flag per chat in the editor's own store, read live. If you turn them on in **Settings → Extras**, Claude's status line and lifecycle events report straight to the app, which makes working, waiting, finished and failed exact and gives the real context size; another switch lists Claude background sessions. A separate switch lets you answer Claude's permission prompts from the notch: when Claude asks to run a command and its window is not in front, a card shows what it wants to do and in which folder, in full, each part of the request on its own line and every character visible, a line break or an accented letter included, with **Allow once**, **Deny**, **Answer in Claude**, and **Always allow** when Claude offered a rule to keep. File changes, tools from MCP servers, and anything too long to show in full, are always left to Claude. With no click in a minute, AgentNotch gives no answer and Claude Code goes on as it would without it. Questions and plans are always answered in Claude; the notice only points you there. Two small extras sit beside them, both off by default: keeping the Mac awake while a session is working, and a mark on a provider's card when its public status page reports Claude Code or Codex having problems. The rules, the measurements behind the thresholds, and the limits are in [docs/architecture.md](docs/architecture.md).

## What it reads and what leaves the machine

Everything is local. By default the app is passive: it writes nothing outside its own folder, and ends an agent process only when you ask it to. The opt-in switches in **Settings → Extras** are the exception, each one off until you turn it on, and each shows the exact change to a Claude login's `settings.json` before making it and undoes it exactly. The only requests that leave the machine go to the Codex and Cursor usage endpoints, one per login, carrying the token that vendor's own tool stored; to Anthropic's usage endpoint in the same way, only if you turn on **Ask Anthropic for Claude usage**; and, only if you turn on the outage marks, an anonymous request to Anthropic's and OpenAI's public status pages every 10 minutes. Tokens are never refreshed or written back. Full list in [SECURITY.md](SECURITY.md).

## Documentation

| Page | For |
|---|---|
| [docs/settings.md](docs/settings.md) | Every setting, its default, and the override files |
| [docs/logins.md](docs/logins.md) | Several logins on one Mac: work and personal side by side, in VS Code and in terminals |
| [docs/architecture.md](docs/architecture.md) | The state model, evidence, thresholds, and scan design |
| [docs/windows.md](docs/windows.md) | How a session is matched to a window or terminal tab; adding an app |
| [docs/providers.md](docs/providers.md) | Adding a provider |
| [docs/signing.md](docs/signing.md) | Why the build is signed locally, and distribution |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Build, test, style |
| [SECURITY.md](SECURITY.md) | What is read, what is sent, how to report a problem |

## Limits

- A session under tmux or ssh has no window this app can reach. It is tracked; a click activates the default terminal chosen in Settings.
- Two Codex processes in the same folder cannot be told apart, because Codex transcripts record no process id. Claude sessions are linked to their exact process through the harness's own session files, checked against the process's start time so a recycled pid is never mistaken for it, and two Claude sessions in one folder are two rows.
- Cursor records no model per chat, so Cursor rows carry no model or context meter, and the process table can only say whether Cursor is open, not which chat is where.
- A card's meters take at most the height of four logins of three meters; past that they scroll. It lists up to 10 open sessions and counts the rest ("+3 more open").
- A run-out forecast is the average since the window opened, kept up until it resets. It does not learn your own pattern, so a burst at the start of a window can read as running out.
- The context meter is an estimate: transcripts record the model but not its window size. The table in Settings can be corrected.
- The Codex extension's server process runs with `/` as its directory, so the process table cannot confirm which workspace it serves. Those sessions rely on the transcript and the editor window instead.

## Trademarks

The Claude and OpenAI marks are trademarks of Anthropic and OpenAI. They are used here to identify the services this app reads; no affiliation or endorsement is implied. Cursor is a trademark of Anysphere; its mark is not reproduced, and a plain geometric cube stands in for it.
