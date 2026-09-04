# Contributing

## Build and test

```sh
./scripts/self-test.sh      # swift run agentnotch-selftest Tests/Fixtures
./scripts/build-app.sh      # release build, signed, into dist/AgentNotch.app
swift test                  # a small XCTest subset; needs Xcode
```

The self-test compiles the core library and runs every check against `Tests/Fixtures`. It needs only the Command Line Tools. Run it before and after a change.

```sh
swift run agentnotch-selftest --inspect
```

prints what the core sees on this machine right now: every agent process with its working directory, tty and account home, the accounts found, and the newest sessions with their state and attribution. Use it to check a parser or process-table change against real data before writing a fixture, and to confirm your install form of each CLI (native installer, npm, Homebrew, editor extension) shows up in the process table.

Set `AGENTNOTCH_SELFTEST_NO_LIVE=1` to skip the few checks that read this machine's process table, for a sandboxed or scrubbed environment.

## Layout

```
Sources/AgentNotchCore/     library, no AppKit or SwiftUI
  Model/                    sessions, snapshot, gauges
  Settings/                 the settings struct, its store, bundled tables
  Scanning/                 scanner, watcher, usage service, completion tracker
  Processes/                process table, environment and ancestry reads
  Windows/                  matching rules, known apps
  Providers/                the protocol, one folder per provider
Sources/AgentNotch/         the app: panels, views, settings window, focusing
Sources/LegacyKeychainShim/ two deprecated Security calls, isolated in C so they warn once, not per build
Sources/agentnotch-selftest/
Tests/Fixtures/<provider>/  transcript samples
docs/
```

The core library must stay free of AppKit and SwiftUI. Anything that needs a window, a running application, or Accessibility belongs in the app target.

## Rules that are not style

- **Thresholds change only with evidence.** The numbers in `StateThresholds` came from real sessions where a sample exists, and from a stated judgement where it does not; `docs/architecture.md` says which is which. A change needs a new sample or a written reason there.
- **Read-only.** The app never writes to a vendor's files or keychain items, and never refreshes a token.
- **No wording matches where an id exists.** Tool calls pair by `tool_use` id, subagents by `toolUseId` in the sidecar, background work by task id. Matching on message text is the fallback, and only where a message has a fixed opening sentence.
- **Fixtures for every rule.** A new state rule comes with a fixture that exercises it and a check in the self-test.

## Style

Swift 6 language mode with strict concurrency. Value types for anything the scanner caches. Comments explain a decision or a constraint, not what the next line does. Keep the measured numbers and the fixes they came from in the comments; they are the reason the code looks the way it does.

## Adding things

- A provider: [docs/providers.md](docs/providers.md).
- An editor or terminal: [docs/windows.md](docs/windows.md). Most need no code at all.
- A setting: add the field with a default to `AppSettings`, decode it with `decodeIfPresent`, document it in `docs/settings.md`, and add a control in `SettingsView`.
- The icon: `App/Logo-source.png` is the artwork; `./scripts/make-icon.sh` fits it onto the macOS icon grid and packs `App/AppIcon.icns`.
