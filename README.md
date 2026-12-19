<p align="center">
  <img src="docs/images/agent-notch.png" width="92" alt="">
</p>

<h1 align="center">Agent Notch</h1>

<p align="center">
  See which coding agents are working, which need you, and how much quota you've used.<br>
  <strong>Claude Code · Codex · Grok Build</strong> · macOS&nbsp;14+
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="docs/settings.md">Settings</a> ·
  <a href="docs/logins.md">Multiple accounts</a> ·
  <a href="#performance">Performance</a> ·
  <a href="#privacy">Privacy</a>
</p>

<p align="center">
  <img src="docs/images/notice.jpg" width="560" alt="Top edge of the screen with a white activity arc on Codex and a notice that Claude needs input in atlas-api">
</p>

In this example, Codex is still working and Claude needs you in **atlas-api**. Click the notice to return to that session.

Agent Notch lives on the left, right or top edge of your Mac screen. Move the pointer to that edge to reveal it. On a MacBook with a camera notch, the top bar sits just below it. You can also put the rings in the menu bar. There's no Dock icon.

## Reading the rings

Each provider gets a ring. The **outer ring** shows usage. Inside, a **spinning white arc** means work is in progress. A **still amber arc** means a session needs your input.

Hover over a ring to see reset times, open sessions and how much context each session has used.

<p align="center">
  <img src="docs/images/codex.jpg" width="380" alt="Codex running GPT-6.3 Astra has used 38% of the current window and 64% of the weekly limit. Two of four open sessions are working.">
  <img src="docs/images/claude.jpg" width="380" alt="Claude Fable 5.2 has separate Personal and Work limits. The Work session needs input and its current limit is forecast to run out in 51 minutes.">
</p>

<p align="center"><em>Sample data with GPT-6.3 Astra in Codex and Claude Fable 5.2 in Claude Code.</em></p>

- **Codex** has four sessions open. Click a row to return to its window or terminal tab. Pin the card to keep it open, or detach it to float above your editor.
- **Claude** shows two accounts. The split ring reads **35 / 64** because Personal has used 35% of its weekly quota and Work has used 64%. The Work account could hit its shorter limit in 51 minutes, even though it resets in two hours.
- **Grok Build** (formerly Cursor) shows desktop sessions and usage for your current billing cycle. Existing Cursor settings carry over.
- **Forecasts** use your average pace since the window opened. A burst of activity can change the estimate. Agent Notch warns you once per window if you're on track to run out early.

<details>
<summary>See the Grok Build desktop card</summary>

<p align="center">
  <img src="docs/images/grok-build.jpg" width="460" alt="Grok Build usage card showing 24% of included usage, 11% of API usage and the map-editor workspace">
</p>

The desktop app still stores its data in the Cursor folder. Agent Notch recognises both `Grok Build.app` and `Cursor.app`. The separate Grok Build terminal app isn't tracked.

</details>

Two or three logins split the ring into halves or thirds. Each segment shows weekly usage or monthly spend. With three logins, the notch shows the highest percentage and the menu bar can show all three. With four or more, the ring shows the busiest login. The card keeps each account separate.

## Install

You'll need macOS 14 or later, Swift 6 and at least one supported agent signed in. The Command Line Tools from Xcode 16 or later are enough. Run `xcode-select --install` if you need them. There are no external package dependencies.

Build on the Mac where you'll use the app. The one-time [signing setup](docs/signing.md) creates a local signing identity in a separate keychain so macOS can remember your permissions across rebuilds.

```sh
git clone https://github.com/SolanaJax/agent-notch.git
cd agent-notch
./scripts/setup-signing.sh
./scripts/self-test.sh
./scripts/build-app.sh
open dist/AgentNotch.app
```

On first launch, look for the callout on the **left edge**. Hover over the notch to dismiss it. Right-click the notch or click the gear on a card to open **Settings**. You can change the placement, choose providers and set different sounds for finished runs, requests for input and usage alerts.

### Set up Claude Code

Session tracking works by default. To see Claude's limits, open **Settings → Extras** and choose one of these options.

- Turn on the **status line** for a login to get the five-hour and weekly limits directly from Claude Code.
- Turn on **Ask Anthropic for Claude usage** to request usage from Anthropic, including per-model limits when available.

Both start off. Extras also lets you enable lifecycle events, see background sessions and answer supported Claude permission requests. Questions and plans stay in Claude Code. See [what each option changes](SECURITY.md#opt-in-switches).

For a second Claude account, open **Settings → Providers → Claude → New login…**. The [login guide](docs/logins.md) covers separate VS Code profiles, terminals and per-project switching.

### Jump to a session

You can check status without granting macOS permissions. **Accessibility** helps Agent Notch find and raise the right window. **Automation** lets it select a tab in Terminal or iTerm2. Without those permissions, a click opens the owning app. For sessions inside tmux or SSH, it opens your configured terminal.

**Running sessions** on the Claude card lists live processes, including chats your editor switched away from. You can end a session there when you're done with it.

## Performance

In the project's [M4 MacBook Air test](docs/architecture.md#performance), Agent Notch used **under 1% CPU while idle** and **3–3.5% of one core** while several agents were writing. The busy measurements covered 30-second intervals with around 100 sessions on the machine. Your results will depend on the workload.

## Privacy

Agent Notch reads local session records and process information. Your prompts and transcripts stay on your Mac. For usage numbers, it contacts Codex and Grok Build with the credentials their tools already store. It reads a Claude token and contacts Anthropic for usage only if you enable **Ask Anthropic for Claude usage**.

Optional outage indicators check Anthropic's and OpenAI's public status pages every ten minutes. See [SECURITY.md](SECURITY.md) for what the app reads, writes and sends.

## Limits

- Agent Notch can't distinguish two Codex processes in the same folder. The editor extension also relies on the transcript and window title to identify a workspace.
- Grok Build's desktop session list doesn't provide a per-chat model or context size.
- Context percentages are estimates when a provider doesn't report the window size. You can adjust model sizes in Settings.
- Each card lists up to ten open sessions and shows how many more are open.

## More details

[All settings](docs/settings.md) · [Session detection](docs/architecture.md#session-state) · [Window matching](docs/windows.md) · [Add a provider](docs/providers.md) · [Contributing](CONTRIBUTING.md) · [Changelog](CHANGELOG.md) · [MIT license](LICENSE)

Agent Notch is independent. Claude, Codex and Grok Build are trademarks of their respective owners. The [Codex icon](Sources/AgentNotchCore/Providers/Codex/CodexGlyph.swift) comes from LobeHub's MIT-licensed icon set.
