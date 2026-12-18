# Adding a provider

A provider is one folder under `Sources/AgentNotchCore/Providers/` and one line in the registry. The app never names a provider, so nothing in the UI changes.

## Checklist

1. Create `Sources/AgentNotchCore/Providers/<Name>/`.
2. Write a type conforming to `ProviderPlugin` (see below). Copy `Codex/CodexProvider.swift` as the simpler starting point; copy `Claude/` if the provider runs subagents or background commands and you need a `settle` step.
3. Write a `TranscriptFolder`: a value type with `ingest(line:)` and `finalize(sessionID:now:)`. It must tolerate malformed lines, records out of order, and re-folding a record it has already seen. A provider whose state is not a transcript returns `EmptyTranscriptFolder()`, no transcript roots, and produces its sessions in `sessions(for:context:)`; `Cursor/` is the example, reading an editor's SQLite store through `SQLiteReader`. A provider with an index of its own can name the files worth reading in `transcriptCandidates`, as `Codex/` does.
4. Read the credential read-only. Never refresh a token.
5. Map the usage response to `UsageGauge` values. Use `quota` as the id of the session window, so the notch picks the right ring, and another id for each longer window (Codex uses `quota-weekly`, Claude `quota-seven-day`). Classify a window by its length where the response gives one, not by its slot. Pass that length as `windowLength` and set `resetsAt`, so the card can say where the window is heading; leave `windowLength` nil when the response does not give it, and nothing is forecast. The usage service stamps `readAt` with the round's time unless the gauge already carries one. On a 429 return `.failed(_, rateLimited: true, retryAfter:)` with the `Retry-After` header through `RetryAfter.seconds(from:)`; the usage service pauses that account and doubles the pause per repeat.
6. Give the process names the provider runs under, so the process table can see it. If a running process carries its account home in an environment variable, name it in `accountEnvironmentVariable`.
7. Add a glyph as normalised path data (below) and a trademark note in the file header.
8. Add fixtures under `Tests/Fixtures/<id>/`: a working session, a finished one, a terminal one, a malformed line. Add checks to `Sources/agentnotch-selftest/main.swift`.
9. Register the plugin in `ProviderRegistry.builtIn`, in the order it should appear on the notch.
10. Add the provider's files to the table in `SECURITY.md`.

## The protocol

```swift
public protocol ProviderPlugin: Sendable {
    var id: String { get }                       // "claude", stable, used in settings and cache keys
    var displayName: String { get }
    var glyphPathData: String { get }
    var accent: RGBA { get }
    var processNames: Set<String> { get }        // ["claude"]
    var nodeScriptMarkers: [String] { get }      // default []: path fragments that identify an npm-installed CLI run under node
    var accountEnvironmentVariable: String? { get }   // default nil
    func defaultAccountHome(home: URL) -> URL?        // default nil: the home a process with that variable unset runs under
    var quotaUnavailableText: String { get }          // default provided
    var usageRequestOffText: String { get }           // default: quotaUnavailableText; shown while the usage request is turned off for the provider
    func isAvailable(home: URL) -> Bool               // default true: whether the tool is installed, which sets the tracking default

    func accounts(context: ProviderContext) -> [ProviderAccount]
    func transcriptRoots(for account: ProviderAccount, context: ProviderContext) -> [URL]
    func transcriptCandidates(for account: ProviderAccount, context: ProviderContext) -> [URL]?   // default nil: let the scanner walk the roots
    func watchedDirectories(context: ProviderContext) -> [URL]      // default []
    func watchedDirectories(for account: ProviderAccount) -> [URL]  // default []: per-account folders whose changes should trigger a scan
    func skipsDirectory(named name: String) -> Bool                 // default false
    func files(_ transcript: URL, under workspace: String) -> Bool  // default false: whether a transcript is kept under that project folder

    func makeFolder(context: ProviderContext) -> any TranscriptFolder
    func sessions(for account: ProviderAccount, context: ProviderContext) -> [AgentSession]   // default []: sessions from a store that is not a transcript
    func settle(_ session: AgentSession, transcript: URL, context: ProviderContext) -> AgentSession   // default: unchanged
    func attributeAccount(for session: AgentSession, accounts: [ProviderAccount]) -> ProviderAccount? // default: project paths, else the only account
    func sessionProcesses(for account: ProviderAccount) -> [(sessionID: String, process: SessionProcess)]   // default []: every process record the harness keeps, session id to pid, start, status and title; the scanner picks the newest live one per session
    func sessionsOnScreen(workspace: String, home: URL) -> EditorScreen?              // default nil: the conversations an editor window on the folder shows, and when the editor last saved that state; a conversation the window may have switched back from is folded away only on state saved after its last record; set `isComplete: false` when a store exists but cannot be read, and no process is ended on it

    func credential(for account: ProviderAccount) -> Result<CredentialToken, CredentialFailure>      // default: not signed in
    func credential(for account: ProviderAccount, gate: UsageRequestGate) -> Result<CredentialToken, CredentialFailure>  // default: credential(for:); the usage service's read, with the gate to ask before each step and to make a copy inside
    func discardCachedCredential(for account: ProviderAccount)                                       // default: nothing
    func discardAllCachedCredentials()                                                               // default: nothing; every copy kept, for any login, while the usage request is turned off
    func credentialRevision(for account: ProviderAccount) -> String?                                // default nil: a cheap stamp of where the credential lives, read without any dialog; when it changes, a token held in memory is dropped and read again
    func fetchUsage(token: CredentialToken, account: ProviderAccount, session: URLSession) async -> UsageOutcome  // default: quotaUnavailableText

    func newAccountHome(named name: String, home: URL) -> URL?                    // default nil: one account per machine
    func newAccountGuide(name: String, accountHome: URL) -> AccountGuide?         // default nil
}
```

Every method with a default has one in a protocol extension, but all of them are also declared in the protocol body. Keep it that way: a method that exists only in an extension is dispatched statically, so a call through `any ProviderPlugin` reaches the default and not your implementation. The self-test checks this for the account guide.

`ProviderContext` carries the provider's settings (extra homes, names, hidden accounts), the thresholds, the model context table, the home directory, and the scan time. Read thresholds from it rather than hard-coding; the settings file can change them.

## What the folder must produce

`finalize` returns an `AgentSession` or nil. Nil means "not a session to show": a subagent transcript, a file with no working directory yet. Set:

- `id` as `"<provider id>:<session id>"`.
- `state`: `.working` while the provider's evidence says so, `.idle` on an explicit end, `.waiting` only if the provider can tell that a person is being asked. Leave the timeout to `thresholds.quietTurn`.
- `completionSignal` true only on an explicit end. This is what shows the finished notice. Set `runFailed` as well when that end reports an error, and the notice says the run stopped with an error. Keep only the fact, never the error text.
- `source`: `.editor`, `.terminal`, or `.unknown`. Record it; do not filter on it. Settings do the filtering.
- `gauges`: a `context` gauge for the session's own context pressure if the transcript reports usage. Account-wide quota belongs in `fetchUsage`, not here.
- `staleAfter`, `backgroundWork`, `pendingCalls` if the provider tracks those; otherwise leave the defaults.
- `lastPrompt` and `lastReply`, the newest prompt the person typed and the newest record the model wrote, if the transcript tells them apart. The Running sessions window shows them.

A file too big to read whole is read as its head and tail, and the folder's `skipped()` is called between the two. Drop anything that claimed to be the latest of something on the strength of the head alone; the default does nothing.

Re-folding must be harmless. The scanner appends new lines to the same folder, and the last line of a read can be torn and handed in twice.

## Accounts

One `ProviderAccount` per login. The id is the home path; the name is what people see. Read `context.settings.accountNames[home.path]` for a user-chosen name and skip ids in `context.settings.hiddenAccounts`. Include `context.settings.extraHomes`. If the provider keeps a local usage cache, return its gauges grouped with `grouped(as: name)`; live numbers replace them.

## Glyphs

Path data is a string of absolute `M`, `L`, `C` and `Z` commands with coordinates in a 0...1 box. Convert the official SVG offline: flatten transforms, convert relative commands and arcs to absolute cubics, then scale into the unit square. The reader in `BrandMarkView.swift` handles nothing else, on purpose.

## Testing

Run `./scripts/self-test.sh`. A provider with no fixture is not done. Fixtures are real transcript shapes with paths and content replaced; keep them small and keep a comment in the self-test saying what each one proves.
