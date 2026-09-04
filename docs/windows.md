# Windows, editors and terminals

A session row and a notice both focus the place the session runs. Four strategies are tried in order.

1. **The matched window.** During each scan, every window of every running application on the known-apps list is read through Accessibility: title and document URL. A session matches a window whose document is inside its working directory, or whose title has a segment equal to the workspace folder name (titles are split on `—`, `–` and `|`). Clicking raises that exact window.
2. **The terminal tab.** If the owning application (next step) is on the list with the `tty` strategy, the exact tab is selected: the process table records the agent's controlling tty, and Terminal.app and iTerm2 expose each tab's tty through Apple Events. That costs one Automation permission prompt per terminal app the first time, and can be turned off in Settings → Apps.
3. **The owning application.** Parent pids are walked from the agent process until one belongs to a running application with a regular activation policy, and that application is activated. The VS Code extension's agent descends from Code; a terminal's from the terminal. This works for any editor or terminal, listed or not, without a bundle id.
4. **The default terminal.** A session under tmux or ssh has no GUI ancestor. If a default terminal is chosen in Settings → Apps, it is activated. An editor session falls back to the `vscode://file` URL handler.

Without the Accessibility permission, strategy 1 is skipped and the others still work. The first click per launch that falls through to them shows the system Accessibility prompt, since activating an application that is already frontmost is invisible.

An entry on the list does two things: its windows are read for matching, and its `strategy` says whether tab selection by tty is possible. The `documentAndTitle`, `title` and `activateOnly` values are descriptive today; matching tries document URL and then title for every listed application regardless.

## Adding an editor or terminal

Most need nothing: strategy 3 finds them. An entry on the known-apps list improves the result from "right app" to "right window" and lets the app read its window titles.

Add one in Settings → Apps → **Add application…**, or in `~/Library/Application Support/AgentNotch/known-apps.json`, or in `settings.json` under `apps.additional`:

```json
{ "bundleID": "dev.zed.Zed", "name": "Zed", "kind": "editor", "strategy": "title" }
```

| Strategy | Use for |
|---|---|
| `documentAndTitle` | Editors that expose `AXDocument` on their windows: the VS Code family. |
| `title` | Editors that put the folder name in the window title. |
| `tty` | Terminals that can be scripted to select a tab by tty. Only Terminal.app and iTerm2 have scripts today; adding another means a case in `WorkspaceFocuser.tabSelectionScript(bundleID:tty:)` in `Sources/AgentNotch/AccessibilityFocus.swift`. |
| `activateOnly` | Everything else. The application is brought forward. |

**Add application…** in Settings creates the entry as a terminal with `activateOnly`; change the kind and strategy with the pickers on its row.

The bundled list is in `Sources/AgentNotchCore/Windows/KnownApps.swift`. A pull request adding a common application there is welcome; include the bundle id (`defaults read /Applications/X.app/Contents/Info CFBundleIdentifier`).

## Limits

- Two Codex processes in the same folder cannot be told apart, since Codex transcripts record no pid; the first matching process is used. Claude sessions carry their exact pid from the harness's session files.
- A terminal multiplexer breaks strategies 2 and 3. A tmux client in a specific terminal cannot be found from the server's process tree.
- Window titles are read only from listed applications, so an unlisted editor gets strategy 3 (the right application) and no title match.
