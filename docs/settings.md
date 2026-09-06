# Settings

Open the window from the right-click menu on any part of the overlay, or from the gear on a card. The same values live in `~/Library/Application Support/AgentNotch/settings.json`. The file is rewritten shortly after each change in the window, and a hand edit is picked up within about twenty seconds. Every key is optional: a missing key takes its default.

## General

| Setting | Key | Default | Effect |
|---|---|---|---|
| Open at login | not stored; uses the system login item | off | Registers the app bundle as a login item. Only works from a built `.app`. |
| Always show the notch | `notch.alwaysVisible` | `false` | On an edge, the notch stays visible instead of hiding when the pointer leaves. In the menu bar, an open card stays until clicked away. |
| Notice when a run finishes | `notices.finished` | `true` | Shows a notice on an explicit end of turn for a session with a window or process. |
| Notice when a run stops for input | `notices.waiting` | `true` | Shows a notice when a session enters the waiting state. |
| Shown for | `notices.finishedSeconds`, `notices.waitingSeconds` | `7`, `15` | Seconds before a notice dismisses itself. 2 to 60 and 2 to 120. |
| Play a sound | `notices.sound` | `false` | System sound with each notice. |
| First-launch callout | `welcomeShown` | `false` | Not in the window. On the first launch with an edge placement, the notch slides out and a callout points at it. Dismissing it, or hovering the notch, sets this to `true`. Delete the key to see the callout again. |

## Providers

One block per provider, under `providers.<id>`. The ids are `claude`, `codex` and `cursor`.

| Setting | Key | Default | Effect |
|---|---|---|---|
| Track | `enabled` | unset | Off removes the provider's ring, card, and sessions. Left unset, a provider is tracked when its tool is on this Mac: Claude and Codex always, Cursor when Cursor is installed or its store was written in the last week. The window shows the effective choice; toggling records it. |
| Show sessions from | `sources` | `["editor","terminal"]` | Which session sources are listed. `unknown` covers SDK runs and entry points this build does not recognise. |
| Logins: added folders | `extraHomes` | `[]` | Home directories beyond the ones discovery finds. Absolute paths; `~` is expanded. |
| Logins: names | `accountNames` | `{}` | Display name per home path. |
| Logins: hidden | `hiddenAccounts` | `[]` | Home paths left out of the notch and cards. |

Discovery finds `~/.claude` (config at `~/.claude.json`), every `~/.claude-<name>` directory that holds a `.claude.json` or a `projects` directory, `~/.codex` or `$CODEX_HOME`, and Cursor's `User` directory under Application Support, whose store holds the editor's own session. A second Cursor profile or install is another `User` directory, added as a login. A running agent whose `CLAUDE_CONFIG_DIR` or `CODEX_HOME` points somewhere not yet known is not attributed until that home is added here. See [logins.md](logins.md).

**New login…** creates `~/.claude-<name>` and shows the sign-in steps; the sheet reports when the login lands. Each login keeps its own subscription, default model, and instructions, and its meters are never merged with another login's. Running one per VS Code profile or terminal profile is covered in [logins.md](logins.md).

## Appearance

| Setting | Key | Default | Effect |
|---|---|---|---|
| Show the notch | `notch.placement` | `"left"` | `"left"`, `"right"`, `"top"`, or `"menuBar"`. Cards, tails, and notices follow. On the top edge the rings run side by side in a bar centred on the screen; on a Mac with a notch of its own the bar grows out of that notch, and at rest it is that notch, with a thin strip below it that wakes it. In the menu bar there is one status item per enabled provider; a left click opens its card below the item, a right click opens the controls. |
| Vertical position | `notch.verticalPosition` | `0.5` | Left and right edges. Where the notch's centre sits: 0 is the top of the visible screen, 1 the bottom, clamped so the notch stays on screen. The window offers Top, Middle and Bottom presets and a 1% stepper. |
| Match the Dock's size | `notch.followDock` | `true` | Edge placements. The slab's thickness, or on the top edge the ring size, follows the Dock, re-read every five seconds. |
| Width | `notch.width` | `62` | Edge placements. Thickness, or ring size on the top edge, in points when not following the Dock. 40 to 120. |
| Show the numbers beside each ring | `notch.menuBarPercentage` | `true` | Menu bar placement. One percentage, or one number per login when there are two. |

## Apps

| Setting | Key | Default | Effect |
|---|---|---|---|
| Select the exact terminal tab | `apps.selectTerminalTabs` | `true` | Uses Apple Events to select the tab whose tty matches the agent, in terminals that support it. One Automation prompt per terminal app. |
| Default terminal | `apps.defaultTerminalBundleID` | none | Activated when a terminal session has no reachable window (tmux, ssh). |
| Additional applications | `apps.additional` | `[]` | Entries of `{bundleID, name, kind, strategy}`. See [windows.md](windows.md). |

## Advanced

Thresholds, under `advanced`. Values in seconds in the file. The window edits `quietTurn`, `agentSilence`, `commandHold` and `usageRefresh` in minutes with a floor of one minute, `openSessionHorizon` in hours with a floor of one hour, and `attentionAfter` in seconds. `commandAbandoned`, `attentionAfterQuiet`, `executingGrace`, `settledWindow` and `pendingCallHorizon` are file-only. See [architecture.md](architecture.md) for where the defaults come from.

| Key | Default | Meaning |
|---|---|---|
| `quietTurn` | `900` | A turn with nothing outstanding stays working this long after its last record. |
| `agentSilence` | `2700` | A subagent that has written nothing for this long is taken as gone. |
| `commandHold` | `3600` | An open command output file holds the session this long after the main loop's last record. |
| `commandAbandoned` | `600` | If the main loop wrote this long after the command's last output, the command is not what it waits on. |
| `attentionAfter` | `60` | An open call with no agent behind it means waiting for a person after this long. Applies to shell calls, which the process table can check, and to calls that are a question by name. |
| `attentionAfterQuiet` | `180` | The same, for a call whose work never reaches the process table, where a long silence has nothing to contradict it. |
| `executingGrace` | `20` | A command counts as still running this long after its shell was last seen, covering the gap before its output lands. |
| `settledWindow` | `120` | If the transcript moved on this far past a call, the call's answer was outside the scan window. |
| `pendingCallHorizon` | `10800` | Calls issued longer ago than this are not considered open. |
| `openSessionHorizon` | `28800` | An idle session leaves the card once it has been silent this long. A session that is working, or waiting for you, is listed however old it is. |
| `usageRefresh` | `300` | How often the usage endpoints are asked, at most. Minimum 60. |

Model context windows, under `models.contextWindows`: a map from model id substring to window size in tokens. Applied over the bundled table. The longest matching substring wins. A model id containing `[1m]` or ending in `-1m` is always 1M, whatever the table says.

The Advanced tab also has **Reveal in Finder**, **Reload from disk**, and **Reset all settings**, which returns every value to its default.

## Override files

Two more files in the same directory are read if present.

`model-context-windows.json`: the same shape as `models.contextWindows`, merged between the bundled table and the settings. Useful for a table shared between machines.

```json
{ "opus-6": 2000000, "haiku": 200000 }
```

`known-apps.json`: an array of known apps, merged between the bundled list and `apps.additional`. Same entry shape as `apps.additional`.

```json
[
  { "bundleID": "com.example.term", "name": "Example Term", "kind": "terminal", "strategy": "activateOnly" }
]
```

## Example file

```json
{
  "providers": {
    "claude": { "sources": ["editor", "terminal"], "accountNames": { "/Users/me/.claude": "Personal" } },
    "codex": { "enabled": false }
  },
  "notch": { "placement": "menuBar" },
  "notices": { "waitingSeconds": 20, "sound": true },
  "apps": { "defaultTerminalBundleID": "com.mitchellh.ghostty" }
}
```
