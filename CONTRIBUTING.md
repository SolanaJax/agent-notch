# Contributing

## Build and test

```sh
./scripts/self-test.sh      # builds the bridge helper, then runs every check
./scripts/build-app.sh      # release build, signed, into dist/AgentNotch.app
swift test                  # a small XCTest subset; needs Xcode
```

The self-test compiles the core library and runs every check against `Tests/Fixtures`. It needs only the Command Line Tools. Run it before and after a change. It is a debug build on purpose: the checks that run the bridge helper need a debug helper, which reads the test socket. A release build of the self-test skips them and says so under the summary, since a release helper would reach the running app's real socket; a debug build without the helper counts that as a failure.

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
- **Profile only what has not been profiled.** `docs/architecture.md` has a Performance section with what was measured, what was fixed and what was ruled out. Read it before looking for CPU or battery savings, and add to it when you measure something new.
- **Passive by default.** The app never writes to a vendor's keychain items and never refreshes a token. It writes to a vendor's files only through a named switch in Settings that is off by default, shows the exact change first, keeps a backup, and can undo it exactly; the same goes for running a vendor's CLI. Each such switch is listed in SECURITY.md with what it writes, where, and how to undo it, and with every switch off the app must behave as if the code were not there.
- **No wording matches where an id exists.** Tool calls pair by `tool_use` id, subagents by `toolUseId` in the sidecar, background work by task id. Matching on message text is the fallback, and only where a message has a fixed opening sentence.
- **Fixtures for every rule.** A new state rule comes with a fixture that exercises it and a check in the self-test. A check that generates its own inputs uses a fixed seed (`SeededRandom`), so every run checks the same cases.

## Style

Swift 6 language mode with strict concurrency. Value types for anything the scanner caches. Comments explain a decision or a constraint, not what the next line does. Keep the measured numbers and the fixes they came from in the comments; they are the reason the code looks the way it does.

## Adding things

- A provider: [docs/providers.md](docs/providers.md).
- An editor or terminal: [docs/windows.md](docs/windows.md). Most need no code at all.
- A setting: add the field with a default to `AppSettings`, decode it with `decodeIfPresent`, document it in `docs/settings.md`, and add a control in `SettingsView`.
- The icon: `App/Logo-source.png` is the artwork; `./scripts/make-icon.sh` fits it onto the macOS icon grid and packs `App/AppIcon.icns`.
