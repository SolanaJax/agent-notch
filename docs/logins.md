# Several logins on one Mac

Claude Code keeps one login per config directory. The default is `~/.claude`. Point `CLAUDE_CONFIG_DIR` at another directory before Claude Code starts, and that run gets its own account, its own settings, and its own quota. Codex works the same way through `CODEX_HOME`.

The usual way to run two accounts is `/login`, back and forth in one place, and a habit of checking which account is active before starting anything. There is a better arrangement: one config directory per account, wired into a VS Code profile or a terminal profile, so a window *is* an account. Nothing to switch, nothing to check, and each account keeps its own default model. Agent Notch was built around that arrangement, and shows each login's quota separately.

- [What a login actually is](#what-a-login-actually-is)
- [Creating a second login](#creating-a-second-login)
- [VS Code: one profile per login](#vs-code-one-profile-per-login)
- [Terminals](#terminals)
- [Other editors](#other-editors)
- [Per project instead of per window](#per-project-instead-of-per-window)
- [What Agent Notch shows](#what-agent-notch-shows)
- [How a session is attributed to a login](#how-a-session-is-attributed-to-a-login)
- [Codex](#codex)
- [Troubleshooting](#troubleshooting)
- [Tokens](#tokens)

## What a login actually is

A config directory. Everything Claude Code knows about you lives in one, so two directories are two independent installs sharing one binary:

| In the directory | What it means for a second login |
|---|---|
| The OAuth account | The subscription being spent. This is the point of the exercise. |
| `settings.json` | `model`, `permissions`, `theme`, and the rest. **The default model is per login**, so work can sit on one model and personal on another with no flag and no `/model`. |
| `CLAUDE.md` | Global instructions. A work login can carry work conventions that never load at home. |
| `commands/`, `skills/`, `plugins/` | Slash commands, skills, and plugins, per login. |
| `projects/` | Transcripts. |
| `.claude.json` | The account record and the list of every folder this login has been used in. |

`~/.claude` keeps its config file *beside* the directory, at `~/.claude.json`. A `CLAUDE_CONFIG_DIR` home keeps it *inside*, at `<dir>/.claude.json`. Agent Notch handles both.

Nothing is shared between logins. That is the feature, and also the one cost: permissions, skills, and `CLAUDE.md` have to be copied into the new home if you want them there. Copying `settings.json` and `CLAUDE.md` across is usually enough.

## Creating a second login

From the app: **Settings → Providers → Claude → New login…**. Give it a name, and it creates `~/.claude-<name>`, shows the steps below, watches the directory, and reports when the login lands. It cannot sign in for you: signing in is a browser flow the CLI runs and writes itself, and this app never writes a token where Claude Code reads one.

By hand, the whole thing is two lines:

```sh
export CLAUDE_CONFIG_DIR="$HOME/.claude-work"
claude /login
```

Name the directory `~/.claude-<name>` and Agent Notch finds it with no settings entry, labelled `<name>`. A directory anywhere else works too; add it under Settings → Providers → Claude → Logins.

Then carry over what you want from the first login:

```sh
cp ~/.claude/CLAUDE.md ~/.claude-work/CLAUDE.md
cp ~/.claude/settings.json ~/.claude-work/settings.json   # then edit "model" for this login
```

## VS Code: one profile per login

VS Code profiles hold their own settings file, so a profile can pin the login, colour the window, and name the title bar. Two windows side by side are then two accounts, permanently, and which is which is readable from across the room.

**1. Create the profile.** Gear in the Activity Bar → **Profiles** → **New Profile**. Name it `Work`, and copy it from your current profile so extensions and keybindings come with it. Leave the default profile as the personal one.

**2. Pin the login and mark the window.** In the Work profile, open **Preferences: Open User Settings (JSON)** from the Command Palette. That file belongs to the profile, not to VS Code as a whole:

```json
{
  "claudeCode.environmentVariables": [
    { "name": "CLAUDE_CONFIG_DIR", "value": "/Users/me/.claude-work" }
  ],
  "window.title": "Work · ${dirty}${activeEditorShort}${separator}${rootName}",
  "workbench.colorCustomizations": {
    "titleBar.activeBackground": "#3b5bdb",
    "titleBar.activeForeground": "#ffffff",
    "titleBar.inactiveBackground": "#3b5bdbaa",
    "statusBar.background": "#3b5bdb",
    "statusBar.foreground": "#ffffff"
  }
}
```

Use an absolute path. `$HOME` and `~` are not expanded here.

**3. Do the same for personal**, in the default profile, with a different colour and title and no environment variable, which leaves it on `~/.claude`. Setting it explicitly is also fine and makes the pair symmetrical:

```json
{
  "claudeCode.environmentVariables": [
    { "name": "CLAUDE_CONFIG_DIR", "value": "/Users/me/.claude" }
  ],
  "window.title": "Personal · ${dirty}${activeEditorShort}${separator}${rootName}",
  "workbench.colorCustomizations": {
    "titleBar.activeBackground": "#2f9e44",
    "titleBar.activeForeground": "#ffffff",
    "statusBar.background": "#2f9e44"
  }
}
```

**4. Open each project in its profile.** **File → New Window with Profile**, or switch the current window from the profile picker. VS Code remembers the profile per folder, so a project opens in the right account from then on, including from the Recent list.

That is the whole setup. A blue title bar reading *Work* is the work account: the Claude Code panel in that window spends that subscription, starts on that login's default model, and loads that login's `CLAUDE.md`, commands, and skills. A terminal opened inside the window inherits the variable, so `claude` typed there is the same login as the panel beside it.

Reload the window after changing the setting. The extension reads the variable when it starts a session.

## Terminals

The extension setting only covers the editor. For terminals outside VS Code, pick whichever of these fits.

**A wrapper on `PATH`**, the simplest thing that works in every terminal:

```sh
cat > /usr/local/bin/claude-work <<'EOF'
#!/bin/sh
export CLAUDE_CONFIG_DIR="$HOME/.claude-work"
exec claude "$@"
EOF
chmod +x /usr/local/bin/claude-work
```

`claude` is personal, `claude-work` is work, and both are visible separately in the notch.

**A dedicated terminal profile**, if you prefer a whole window per account. In iTerm2, duplicate a profile, give it its own colours, and set its command to a login shell that exports the variable first:

```
/bin/zsh -lc 'export CLAUDE_CONFIG_DIR="$HOME/.claude-work"; exec /bin/zsh -l'
```

Terminal.app does the same through a profile's *Run command*, with *Run inside shell* ticked. Every tab in that window is then the work login, matching the coloured VS Code window.

Do not put a bare `export CLAUDE_CONFIG_DIR=...` in `.zshrc` unless you want *every* shell on the machine to be that login, editor terminals included.

## Other editors

The rule is only that the variable is set in the environment of the process that runs `claude`.

- **Grok Build (formerly Cursor) and Windsurf** are VS Code forks with the same profiles and the same extension setting. The steps above apply unchanged.
- **JetBrains IDEs**: set the variable for the IDE process itself, or run Claude Code from a terminal profile inside it that exports the variable.
- **Anything else**: launch it from a shell that has the variable exported.

## Per project instead of per window

If accounts split by folder rather than by window, [direnv](https://direnv.net) does it without profiles. Put an `.envrc` at the top of the work tree:

```sh
export CLAUDE_CONFIG_DIR="$HOME/.claude-work"
```

Run `direnv allow` once. Any shell entering that folder is the work login, and any editor launched from that shell inherits it. The trade-off is that the window is no longer labelled, so it is worth pairing with the wrapper above rather than relying on memory.

## What Agent Notch shows

Two logins are two subscriptions, so their meters are never merged. An average would hide the login that is nearly out.

- **The notch ring** splits into halves for two logins and thirds for three. The arcs follow the card's alphabetical order, from left to right for two and left, bottom, right for three. Each third fills clockwise. Each arc shows the share of that login's weekly allowance used across all models. If there's no weekly reading, the arc uses the session window or, for spend-only logins, actual monthly spend. The arc colours match those meters on the card. The notch shows both numbers under the halves and only the busiest percentage under the thirds. One login gets a full ring. With four or more, one ring shows the busiest session window.
- **The card** carries a headed block of meters per login: every quota window, each under its login's name.
- **Every session row** is labelled with the login it belongs to, so a list of open sessions reads as work or personal at a glance.
- **The menu bar item** uses the same arcs and can show all the numbers beside them, such as `41/80` or `41/80/12`, each in its arc's colour.

Under **Settings → Providers → Claude → Logins**, each discovered home has a name field and a visibility toggle. Rename `default` to `Personal` if that reads better, and hide any home that is a backup rather than a login.

## How a session is attributed to a login

Transcripts record no account, so attribution walks four steps in order and stops at the first that answers:

1. **The harness's own session file.** Claude Code records the process id running each transcript, which ties a session to an exact process, and that process to its login. The pid is trusted only while the process's start time agrees with the file, so a pid the system has handed on is not mistaken for the session; a file that gives no start time has nothing to compare and is trusted as it is. This also tells two sessions in the same folder apart.
2. **The running process's environment.** A `claude` process started under `CLAUDE_CONFIG_DIR` carries the variable, read through `sysctl`, which needs no permission for your own processes. Exact, live, terminal or editor.
3. **A running process with the variable unset**, which means the default home. This outranks the next step, because several logins can list the same folder.
4. **The login's project list.** `.claude.json` records every folder the login has been used in. This is what covers sessions whose process has already exited.

Live sessions are therefore attributed exactly. A finished session in a folder both logins have used can be labelled with the wrong one, because the only remaining evidence is a folder both of them claim.

<a id="cursor"></a>

## Grok Build

One account per Grok Build desktop profile in a Cursor `User` directory, `~/Library/Application Support/Cursor/User` by default. The account read is the one the editor is signed into, taken from the editor's own store, so there is nothing to sign in to here. A second profile or install is another `User` directory, added under Settings → Providers → Cursor → Logins.

## Codex

One account per home, `~/.codex` by default, `CODEX_HOME` to move it. Agent Notch reads `CODEX_HOME` from its own environment and lists `~/.codex`; a second Codex home is added under Settings → Providers → Codex → Logins. Everything above about wrappers, terminal profiles, and direnv applies, with `CODEX_HOME` in place of `CLAUDE_CONFIG_DIR`.

## Troubleshooting

**A new login does not appear.** The directory has to hold a `.claude.json` or a `projects` directory to count as a login rather than an empty folder. Finish `claude /login` once, and it appears.

**A session shows no login, or the wrong one.** If its process was started with the variable pointing at a home Agent Notch does not know, add that folder under Settings → Providers → Claude → Logins. Until then the session is not attributed.

**A backup is listed as a login.** Anything named `~/.claude-<something>` holding a config file or transcripts is picked up. Rename backups to something outside that pattern, or hide them in Settings.

**Both logins show the same transcripts.** If a `projects` directory has been symlinked to another home's, all logins share one transcript store. Agent Notch resolves the symlink and scans it once, and attribution still works, because it runs off each login's own `.claude.json` and the process table rather than off the directory a transcript sits in.

**Everything is suddenly one login.** An `export CLAUDE_CONFIG_DIR=...` in `.zshrc` or `.zprofile` reaches every shell and every app launched from one, including VS Code when opened with `code .`. Move it to a wrapper or a terminal profile.

**The editor panel and the terminal disagree.** The extension reads the variable at session start. Reload the VS Code window after changing the profile setting.

**Quota looks wrong for one login.** With **Ask Anthropic for Claude usage** on in **Settings → Extras**, each login's usage is fetched with that login's own token. Right-click the notch → **Refresh usage now**. If a login shows nothing at all, see [signing.md](signing.md) for the keychain path. With it off, a login's limits come from its status line, also in **Settings → Extras**, and show once a session of that login has had a reply.

## Tokens

The app reads no Claude token unless **Ask Anthropic for Claude usage** is on in **Settings → Extras**. Each login's token is a separate keychain item, named for a hash of the directory path. With the switch on, the app reads it once per token lifetime and keeps its own copy in an item it owns (a token kept in a `.credentials.json` file is read from there and not copied), so the read costs at most one dialog per login, usually none. Tokens are read only, never refreshed and never written back. Details in [signing.md](signing.md).
