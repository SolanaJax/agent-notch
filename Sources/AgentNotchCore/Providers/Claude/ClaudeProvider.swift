import CryptoKit
import Foundation

/// Anthropic's Claude Code: the CLI and the editor extensions. One account per
/// config home (`~/.claude`, `~/.claude-<name>`, or any `CLAUDE_CONFIG_DIR`),
/// transcripts under `projects/`, the OAuth token in the keychain, quota from the
/// OAuth usage endpoint.
public struct ClaudeProvider: ProviderPlugin {
    public let id = "claude"
    public let displayName = "Claude"
    public let glyphPathData = ClaudeGlyph.pathData
    public let accent = RGBA(0.851, 0.467, 0.341)
    public let processNames: Set<String> = ["claude"]
    public let nodeScriptMarkers = ["@anthropic-ai/claude-code", "claude-code/cli.js"]
    public let accountEnvironmentVariable: String? = "CLAUDE_CONFIG_DIR"

    public func defaultAccountHome(home: URL) -> URL? { home.appending(path: ".claude", directoryHint: .isDirectory) }
    public let quotaUnavailableText = "No usage data available yet."
    public let usageRequestOffText = "No limits yet. In Settings, Extras, turn on the status line for a login, or the usage request."

    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// Local caches refresh whenever the user works, so they run hours old rather
    /// than minutes. Accept a wide window and let the UI show the age.
    public static let cacheMaximumAge: TimeInterval = 12 * 3600

    public init() {}

    // MARK: Accounts

    /// Every directory named `~/.claude` or `~/.claude-<name>` plus the extra homes
    /// from settings, when it holds a readable `.claude.json`.
    public func accounts(context: ProviderContext) -> [ProviderAccount] {
        Self.candidateHomes(home: context.home, extra: context.settings.extraHomes)
            .filter { !context.settings.hiddenAccounts.contains($0.path) }
            .compactMap { account(at: $0, context: context) }
    }

    public static func candidateHomes(home: URL, extra: [String] = []) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        var homes = contents
            .filter { $0 == ".claude" || $0.hasPrefix(".claude-") }
            .sorted()
            .map { home.appending(path: $0, directoryHint: .isDirectory) }
        homes.append(contentsOf: extra.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) })
        var seen = Set<String>()
        return homes
            .map { $0.standardizedFileURL }
            .filter { seen.insert($0.path).inserted }
            .filter { url in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
            }
    }

    /// The config file of a home. Claude Code writes the default home's file to
    /// `~/.claude.json`, beside `~/.claude`, not inside it; a `CLAUDE_CONFIG_DIR` home
    /// gets `<dir>/.claude.json`. A stub can exist at `~/.claude/.claude.json` from a
    /// run that pointed the variable at the default home, so the real file is
    /// preferred and the stub is the fallback.
    public static func configFile(for home: URL) -> URL {
        let inside = home.appending(path: ".claude.json")
        guard home.lastPathComponent == ".claude" else { return inside }
        let beside = home.deletingLastPathComponent().appending(path: ".claude.json")
        return FileManager.default.fileExists(atPath: beside.path) ? beside : inside
    }

    public func account(at home: URL, context: ProviderContext) -> ProviderAccount? {
        let data = try? Data(contentsOf: Self.configFile(for: home))
        let hasTranscripts = FileManager.default.fileExists(atPath: home.appending(path: "projects").path)
        // A home is a login when it has a config file or transcripts. A directory with
        // neither is a backup or an empty folder.
        guard data != nil || hasTranscripts else { return nil }
        let result = data.map { ClaudeQuotaCache.result(from: $0, now: context.now, maximumAge: Self.cacheMaximumAge) }
        let name = context.settings.accountNames[home.path] ?? Self.displayName(for: home)
        return ProviderAccount(
            providerID: id,
            id: home.path,
            name: name,
            home: home,
            gauges: result?.gauges.map { $0.grouped(as: name, account: home.path) } ?? [],
            fetchedAt: result?.fetchedAt,
            projectPaths: data.map(Self.projectPaths(from:)) ?? []
        )
    }

    /// `~/.claude` is "default"; `~/.claude-work` is "work"; anything else is its
    /// directory name.
    public static func displayName(for home: URL) -> String {
        let component = home.lastPathComponent
        if component == ".claude" { return "default" }
        if component.hasPrefix(".claude-") { return String(component.dropFirst(".claude-".count)) }
        return component
    }

    private static func projectPaths(from data: Data) -> Set<String> {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = root["projects"] as? [String: Any] else { return [] }
        return Set(projects.keys.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
    }

    // MARK: Transcripts

    public func transcriptRoots(for account: ProviderAccount, context: ProviderContext) -> [URL] {
        [account.home.appending(path: "projects", directoryHint: .isDirectory)]
    }

    /// The harness's temporary root: a background command's exit line lands there,
    /// and watching it turns that into a rescan within a second instead of on the
    /// fallback timer. The controller ignores everything under it but `tasks/`.
    public func watchedDirectories(context: ProviderContext) -> [URL] {
        [ClaudeWorkProbe.temporaryRoot]
    }

    /// The session registry, so a prompt opening, which writes nothing to the
    /// transcript, is seen at once.
    public func watchedDirectories(for account: ProviderAccount) -> [URL] {
        [account.home.appending(path: "sessions", directoryHint: .isDirectory)]
    }

    /// Agents write their transcripts under `subagents`, and the probe reads those
    /// directly. `tool-results` holds saved tool output, never a transcript, and was
    /// most of what each walk stat'd.
    public func skipsDirectory(named name: String) -> Bool { name == "subagents" || name == "tool-results" }

    /// Claude Code keeps a project's transcripts in a directory named after the
    /// project's path, with every character that is not an ASCII letter or digit
    /// written as a hyphen. That name follows the folder a chat is resumed in, while
    /// the records inside keep naming the folder each was written in.
    public func files(_ transcript: URL, under workspace: String) -> Bool {
        transcript.deletingLastPathComponent().lastPathComponent == Self.projectDirectoryName(for: workspace)
    }

    static func projectDirectoryName(for path: String) -> String {
        String(path.unicodeScalars.map { scalar -> Character in
            let keeps = scalar.isASCII && CharacterSet.alphanumerics.contains(scalar)
            return keeps ? Character(scalar) : "-"
        })
    }

    public func makeFolder(context: ProviderContext) -> any TranscriptFolder {
        ClaudeTranscriptFolder(providerID: id, thresholds: context.thresholds, contextWindows: context.contextWindows)
    }

    public func settle(_ session: AgentSession, transcript: URL, context: ProviderContext) -> AgentSession {
        ClaudeWorkProbe.settle(session, transcript: transcript, thresholds: context.thresholds, now: context.now)
    }

    /// Claude Code writes `<home>/sessions/<pid>.json` for every running session,
    /// naming its session id, working directory, and when it registered. That is an
    /// exact link from a transcript to its process, where the working directory alone
    /// cannot separate two sessions in one folder. Files of exited processes linger;
    /// the caller checks the pid against the process table and its start time against
    /// the record, so neither a stale file nor a recycled pid claims a session.
    /// Recent versions also record whether the session is idle, busy, or waiting on a
    /// person. Waiting is taken as the session's state, since only the harness knows
    /// a prompt is on screen; idle is read as one of the checks before a left-behind
    /// conversation is folded away or ended, and otherwise the transcript decides.
    public func sessionProcesses(for account: ProviderAccount) -> [(sessionID: String, process: SessionProcess)] {
        let directory = account.home.appending(path: "sessions", directoryHint: .isDirectory)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        return entries.filter { $0.pathExtension == "json" }.compactMap(Self.readRecord)
    }

    /// Claude Code rewrites a record in place with `writeFile`, not by rename, so a
    /// read can land between the truncate and the write and find it empty or cut
    /// short; the session would lose its process, or its open prompt, for that scan.
    /// A torn read is tried again a moment later. A whole file that is not a session
    /// record, such as a key file, is not.
    ///
    /// The file's date is taken before the read and again after it. Only when the two
    /// agree is it the date of the contents read, kept as `recordModified`; a date
    /// taken later could belong to a newer write, such as one marking the session
    /// busy, and would then vouch for an idle state that is no longer true.
    public static func readRecord(_ url: URL) -> (sessionID: String, process: SessionProcess)? {
        var lastRead: (sessionID: String, process: SessionProcess)?
        for attempt in 0..<3 {
            let before = LingeringProcess.modificationDate(of: url.path)
            guard let data = try? Data(contentsOf: url) else { return nil }
            if let record = sessionProcess(from: data, file: url) {
                let after = LingeringProcess.modificationDate(of: url.path)
                if let before, before == after { return (record.sessionID, record.process.modified(before)) }
                lastRead = record
            } else if (try? JSONSerialization.jsonObject(with: data)) != nil {
                return nil
            }
            if attempt < 2 { usleep(15_000) }
        }
        return lastRead
    }

    /// One registry record. `startedAt` is epoch milliseconds; `procStart`, a ctime
    /// string in UTC, is the same fact and is not read, because a timezone slip there
    /// is a whole day of error. An idle record is idle since the later of its two
    /// stamps: a rename moves `updatedAt` without touching the status.
    public static func sessionProcess(from data: Data, file: URL? = nil) -> (sessionID: String, process: SessionProcess)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = JSON.string(root["sessionId"]),
              let pid = JSON.number(root["pid"]).flatMap({ Int32(exactly: $0) }) else { return nil }
        let status = JSON.string(root["status"])
        let idleSince = status == "idle"
            ? [root["updatedAt"], root["statusUpdatedAt"]].compactMap { Date.parseAgentTimestamp($0) }.max()
            : nil
        // Written the moment a prompt opens, in the terminal and in the editor alike:
        // "permission prompt" for a tool waiting on approval, "input needed" for a
        // question.
        let waitingFor = status == "waiting" ? JSON.string(root["waitingFor"]) ?? "input needed" : nil
        return (sessionID, SessionProcess(pid: pid, startedAt: Date.parseAgentTimestamp(root["startedAt"]), idleSince: idleSince, title: JSON.string(root["name"]), waitingFor: waitingFor, record: file))
    }

    // MARK: Editor panels

    /// The editors that host the extension, by their folder under Application Support.
    static let editorDirectories = ["Code", "Code - Insiders", "Cursor", "Windsurf", "VSCodium"]

    /// The conversations an editor window on `workspace` has on screen: the one each
    /// Claude view shows, and those open as editor tabs, from the state the editor
    /// saves for the folder. Nil when no editor has saved state for it. A window on a
    /// multi-root workspace saves under its workspace file instead and is not found.
    /// A store that is there but cannot be read marks the answer incomplete.
    ///
    /// Whole means nothing that could name a conversation on screen in this folder was
    /// left unread: every editor's storage listed, every workspace entry's folder
    /// known (a multi-root workspace, whose folders this does not read, could hold
    /// this one, and an entry that cannot be looked into could too), every store for
    /// the folder read through its write-ahead log, every panel record parsed with
    /// every conversation id in it well formed, and no store written to while it was
    /// read.
    ///
    /// The evidence also holds each editor's storage folder and every entry's
    /// `workspace.json`, as they were before they were read, so a window opened on
    /// the folder since, which adds or names an entry, counts as a change.
    public func sessionsOnScreen(workspace: String, home: URL) -> EditorScreen? {
        var found: EditorScreen?
        var complete = true
        var evidence: [String: Date] = [:]
        for editor in Self.editorDirectories {
            let storage = home.appending(path: "Library/Application Support/\(editor)/User/workspaceStorage", directoryHint: .isDirectory)
            evidence[storage.path] = LingeringProcess.modificationDate(of: storage.path) ?? .distantPast
            guard let ids = try? FileManager.default.contentsOfDirectory(atPath: storage.path) else {
                if !Self.isKnownAbsent(storage.path) { complete = false }
                continue
            }
            for id in ids {
                let entryFile = storage.appending(path: id, directoryHint: .isDirectory).appending(path: "workspace.json").path
                evidence[entryFile] = LingeringProcess.modificationDate(of: entryFile) ?? .distantPast
                switch Self.workspaceTarget(id: id, storage: storage) {
                case .none: continue
                case .unknown:
                    complete = false
                    continue
                case .folder(let folder):
                    guard folder == workspace else { continue }
                }
                let store = storage.appending(path: id, directoryHint: .isDirectory).appending(path: "state.vscdb")
                let files = [store.path, store.path + "-wal"]
                let before = files.map { LingeringProcess.modificationDate(of: $0) ?? .distantPast }
                // Never `immutable=1` here: it skips the write-ahead log, where the
                // latest panel state may still sit.
                guard let rows = SQLiteReader.rows(in: store, sql: Self.panelStateQuery, allowImmutable: false) else {
                    complete = false
                    continue
                }
                let after = files.map { LingeringProcess.modificationDate(of: $0) ?? .distantPast }
                if before != after || !Self.panelRowsAreWhole(rows) { complete = false }
                for (file, date) in zip(files, before) { evidence[file] = date }
                // A write may still sit in the write-ahead log beside the database.
                let savedAt = before.max() ?? .distantPast
                // The oldest save across editors on the folder: one that has not saved
                // since its panel moved must not be outvoted by one that just has.
                found = EditorScreen(shown: (found?.shown ?? []).union(Self.sessionsOnScreen(in: rows)), savedAt: min(found?.savedAt ?? .distantFuture, savedAt))
            }
        }
        return found.map { EditorScreen(shown: $0.shown, savedAt: $0.savedAt, isComplete: complete, evidence: evidence) }
    }

    /// What one workspace storage entry is for.
    enum WorkspaceTarget: Equatable {
        /// No `workspace.json`: an empty window, which shows no folder's chats. Also
        /// a plain file in the storage folder, which is not an entry at all.
        case none
        case folder(String)
        /// A multi-root workspace, a remote folder, or an entry or file that cannot
        /// be read.
        case unknown
    }

    /// Whether a path is known not to be there: nothing at it, or a plain file where a
    /// folder on the way to it should be. `fileExists` answers no as well when a
    /// folder above cannot be looked into, and a storage folder hidden that way could
    /// hold a window on this folder, so only these two errors count as absent.
    static func isKnownAbsent(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) != 0 else { return false }
        return errno == ENOENT || errno == ENOTDIR
    }

    static func workspaceTarget(id: String, storage: URL) -> WorkspaceTarget {
        let file = storage.appending(path: id, directoryHint: .isDirectory).appending(path: "workspace.json")
        var info = stat()
        if stat(file.path, &info) != 0 {
            // Only a file known not to be there, or an entry that is a plain file, is
            // no workspace. An entry that cannot be looked into, for want of
            // permission or anything else, could name this folder.
            return errno == ENOENT || errno == ENOTDIR ? .none : .unknown
        }
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let folder = JSON.string(root["folder"]), let url = URL(string: folder), url.isFileURL else { return .unknown }
        return .folder(URL(fileURLWithPath: url.path).standardizedFileURL.path)
    }

    /// Every panel record parses and says what it shows. A view with no
    /// conversation in it has a state with no session id, which is whole; a session
    /// id that is there but not a well-formed id (not text, empty, or not the shape
    /// of a transcript's name) is not, since the conversation it stands for cannot be
    /// known.
    public static func panelRowsAreWhole(_ rows: [SQLiteReader.Row]) -> Bool {
        rows.allSatisfy { row in
            guard let key = row["key"], let value = row["value"], let root = JSON.object(value) else { return false }
            if key == "Anthropic.claude-code" {
                guard let tabs = root["panelTabSessions"] else { return true }
                guard let list = tabs as? [Any] else { return false }
                return list.allSatisfy { isSessionID(JSON.dictionary($0)?["sessionId"]) }
            }
            guard let state = root["webviewState"] else { return true }
            guard let view = JSON.string(state).flatMap(JSON.object) else { return false }
            return view["sessionID"] == nil || isSessionID(view["sessionID"])
        }
    }

    /// A conversation id as the scanner names sessions: the name of a transcript
    /// file, so letters, digits, `-` and `_` only.
    static func isSessionID(_ value: Any?) -> Bool {
        guard let id = value as? String, (1...128).contains(id.count) else { return false }
        return id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
    }

    static let panelStateQuery = "select key, value from ItemTable where key like 'memento/webviewView.claudeVSCode%' or key = 'Anthropic.claude-code'"

    /// Each Claude view's saved webview state names the conversation it shows; the
    /// extension's own record lists the ones open in editor tabs.
    public static func sessionsOnScreen(in rows: [SQLiteReader.Row]) -> Set<String> {
        var ids = Set<String>()
        for row in rows {
            guard let key = row["key"], let value = row["value"], let root = JSON.object(value) else { continue }
            if key == "Anthropic.claude-code" {
                for entry in root["panelTabSessions"] as? [Any] ?? [] {
                    if let id = JSON.string(JSON.dictionary(entry)?["sessionId"]) { ids.insert(id) }
                }
            } else if let state = JSON.string(root["webviewState"]).flatMap(JSON.object), let id = JSON.string(state["sessionID"]) {
                ids.insert(id)
            }
        }
        return ids
    }

    // MARK: Credentials

    /// The keychain service holding a login's OAuth token.
    ///
    /// Every `CLAUDE_CONFIG_DIR` gets its own item, named for the first eight hex
    /// digits of the SHA-256 of the directory's absolute path; the default `~/.claude`
    /// home uses the bare name.
    public static func keychainService(for configHome: URL) -> String {
        let path = configHome.standardizedFileURL.path
        guard path.hasSuffix("/.claude") == false else { return "Claude Code-credentials" }
        return "Claude Code-credentials-\(shortHash(path))"
    }

    /// Where this app keeps its own copy of a login's token. An app reads an item it
    /// created itself without any prompt, so the token is copied here once and read
    /// from here afterwards; that is what makes a keychain prompt a one-time event.
    public static func cacheKeychainService(for configHome: URL) -> String {
        "\(cacheServicePrefix)\(shortHash(configHome.standardizedFileURL.path))"
    }

    /// What every copy this app keeps starts its name with, and the label each is
    /// stored under. Together they find the copies of every login, with no need to
    /// know the logins (`discardAllCachedCredentials`).
    static let cacheServicePrefix = "AgentNotch-credentials-"
    static let cacheLabel = "Agent Notch usage token cache"

    private static func shortHash(_ path: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(8))
    }

    /// Token for one login, from the cheapest source that has a live one: a
    /// `.credentials.json` file, this app's own keychain copy, Claude Code's item read
    /// silently, the `security` tool, and only then Claude Code's item with a dialog.
    ///
    /// macOS gates each item twice: an access list naming this app by its signing
    /// identity, and a partition list naming it by the hash of the exact binary when
    /// the certificate carries no Team ID. A rebuilt app is a stranger to every item
    /// until allowed once more, and Claude Code itself sometimes resets the whole
    /// list when it refreshes a token. The `security` tool is the one reader those
    /// resets always readmit, because the item is written through it.
    public func credential(for account: ProviderAccount) -> Result<CredentialToken, CredentialFailure> {
        Self.credential(configHome: account.home)
    }

    public func credential(for account: ProviderAccount, gate: UsageRequestGate) -> Result<CredentialToken, CredentialFailure> {
        Self.credential(configHome: account.home, gate: gate)
    }

    /// `gate` is asked before each step that reads, so a usage request turned off
    /// while one step waits, as on a keychain dialog, starts no further one, and the
    /// copy is made inside it, so none is made once the request is off. A read cut
    /// short this way answers "not signed in"; the usage service drops that answer.
    public static func credential(configHome: URL, gate: UsageRequestGate = .open) -> Result<CredentialToken, CredentialFailure> {
        let cutShort = Result<CredentialToken, CredentialFailure>.failure(.notSignedIn)
        guard gate.isWanted else { return cutShort }

        // A credentials file is used when it holds a live token; an expired or
        // unreadable one does not stop the keychain from being asked.
        if let raw = try? Data(contentsOf: configHome.appending(path: ".credentials.json")),
           let token = parseCredentials(raw), !token.isExpired {
            return .success(token)
        }
        guard gate.isWanted else { return cutShort }

        let cacheService = cacheKeychainService(for: configHome)
        let claudeService = keychainService(for: configHome)
        // Claude Code's item is asked when it last changed, which needs no access to
        // its data and raises no dialog. The copy this app keeps records the stamp it
        // was taken at, so the two together say whether a re-read could return
        // anything new. An unchanged item cannot, and re-reading one can only cost a
        // dialog; an expired token stays unchanged until the CLI rotates it, which
        // can be hours.
        let source = Keychain.itemStamp(service: claudeService)
        let sourceStamp: String? = if case .modified(let date) = source { stamp(date) } else { nil }
        guard gate.isWanted else { return cutShort }

        let own = Keychain.readOwnItem(service: cacheService)
        let cached = own.flatMap { parseCredentials($0.data) }
        switch reuse(cached: cached, storedStamp: own?.comment, sourceStamp: sourceStamp, sourceMissing: source == .missing) {
        case .serveCached:
            if let cached { return .success(cached) }
        case .expiredUnchanged:
            return .failure(.expired)
        case .readSource:
            break
        }
        guard gate.isWanted else { return cutShort }

        let silent = Keychain.value(service: claudeService, interactive: false, while: { gate.isWanted })
        let outcome: Result<Data, CredentialFailure>
        if case .failure(.denied) = silent {
            guard gate.isWanted else { return cutShort }

            // The copy in hand is never served here: the item moved since it was
            // taken, so it may be another login's token by now, as after signing in
            // to another account. It is read with a dialog, as with no copy at all;
            // refused, the login keeps its last meters, marked old with why.
            if let raw = Keychain.securityToolRead(service: claudeService) {
                outcome = .success(raw)
            } else {
                guard gate.isWanted else { return cutShort }

                outcome = Keychain.value(service: claudeService, interactive: true, while: { gate.isWanted })
            }
        } else {
            outcome = silent
        }
        switch outcome {
        case .failure(let failure):
            return .failure(failure)
        case .success(let raw):
            guard let token = parseCredentials(raw) else { return .failure(.notSignedIn) }
            // The copy is kept whether the token is live or expired, with the stamp of
            // the item it came from. An expired copy is what lets the next call answer
            // "still expired" from the stamp alone instead of reading the item again.
            gate.ifWanted {
                Keychain.replaceOwnItem(service: cacheService, label: cacheLabel, data: raw, comment: sourceStamp)
            }
            guard gate.isWanted else { return cutShort }

            return token.isExpired ? .failure(.expired) : .success(token)
        }
    }

    /// What a credential read should do, given the copy in hand and whether the
    /// source item has changed since the copy was taken.
    public enum CredentialReuse: Sendable, Equatable {
        /// The copy is live, and its stamp and the source's are both known and equal.
        case serveCached
        /// The copy is expired and the source has not moved, so reading it would
        /// return the same expired token.
        case expiredUnchanged
        /// No copy, the source has changed since it was taken, or either stamp is
        /// not known.
        case readSource
    }

    /// The copy is used only when both stamps are known and equal. A copy with no
    /// stamp, or a source that will not say when it last changed, cannot show the
    /// copy is still this login's token: after signing in to another account it
    /// would be the old one's, and its meters would show under the new one. Then the
    /// source is read the usual way, and if that gives nothing the login keeps its
    /// last meters, marked old with why. `sourceMissing` is the source item being
    /// gone, as after a sign-out.
    public static func reuse(cached: CredentialToken?, storedStamp: String?, sourceStamp: String?, sourceMissing: Bool = false) -> CredentialReuse {
        guard let cached, !sourceMissing, let storedStamp, let sourceStamp, storedStamp == sourceStamp else { return .readSource }
        return cached.isExpired ? .expiredUnchanged : .serveCached
    }

    /// The stamp stored beside the copy: the source item's modification time, to
    /// the millisecond, as text the keychain will hold in a comment attribute.
    static func stamp(_ date: Date) -> String {
        String(format: "%.3f", date.timeIntervalSince1970)
    }

    /// The credentials file's modification date and Claude Code's keychain item's,
    /// neither of which needs the secret or raises a dialog. Claude Code rewrites
    /// one of them each time it rotates the token. Nil when the item will not say
    /// when it last changed: half a revision cannot show the token is unchanged, so
    /// a token held in memory is not reused on it.
    public func credentialRevision(for account: ProviderAccount) -> String? {
        let file = (try? FileManager.default.attributesOfItem(atPath: account.home.appending(path: ".credentials.json").path))?[.modificationDate] as? Date
        return Self.credentialRevision(file: file, item: Keychain.itemStamp(service: Self.keychainService(for: account.home)))
    }

    /// The revision made of the file's date and the item's stamp, apart from reading
    /// them, so a self-test can give it an item that will not say.
    public static func credentialRevision(file: Date?, item: Keychain.ItemStamp) -> String? {
        let itemPart: String? = switch item {
        case .modified(let date): stamp(date)
        case .missing: "missing"
        case .unknown: nil
        }
        guard let itemPart else { return nil }
        return "\(file.map(stamp) ?? "-")|\(itemPart)"
    }

    public func discardCachedCredential(for account: ProviderAccount) {
        Keychain.deleteOwnItem(service: Self.cacheKeychainService(for: account.home))
    }

    public func discardAllCachedCredentials() {
        Keychain.deleteOwnItems(label: Self.cacheLabel, servicePrefix: Self.cacheServicePrefix)
    }

    /// Shape written by Claude Code: `{ "claudeAiOauth": { accessToken, expiresAt } }`,
    /// where `expiresAt` is epoch milliseconds.
    public static func parseCredentials(_ data: Data) -> CredentialToken? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let access = oauth["accessToken"] as? String,
              !access.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let expiry = JSON.number(oauth["expiresAt"]).map {
            Date(timeIntervalSince1970: $0 > 10_000_000_000 ? $0 / 1_000 : $0)
        }
        return CredentialToken(value: access.trimmingCharacters(in: .whitespacesAndNewlines), accountID: nil, expiresAt: expiry)
    }

    // MARK: Usage

    public func fetchUsage(token: CredentialToken, account: ProviderAccount, session: URLSession) async -> UsageOutcome {
        var request = URLRequest(url: Self.usageURL)
        request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed("unexpected response") }
            switch http.statusCode {
            case 200:
                guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return .failed("unreadable response")
                }
                return UsageOutcome(gauges: ClaudeQuotaCache.gauges(fromUtilization: body))
            case 401, 403:
                return .failed("sign in again", unauthorized: true)
            case 429:
                return .failed("rate limited", rateLimited: true, retryAfter: RetryAfter.seconds(from: http))
            default:
                return .failed("HTTP \(http.statusCode)")
            }
        } catch {
            return .failed("unreachable")
        }
    }
}

public extension ClaudeProvider {
    /// `~/.claude-<name>`, which discovery picks up without any settings entry.
    func newAccountHome(named name: String, home: URL) -> URL? {
        let slug = name.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !slug.isEmpty else { return nil }
        return home.appending(path: ".claude-\(slug)", directoryHint: .isDirectory)
    }

    func newAccountGuide(name: String, accountHome: URL) -> AccountGuide? {
        let path = accountHome.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "$HOME")
        let editorSnippet = """
        "claudeCode.environmentVariables": [
          { "name": "CLAUDE_CONFIG_DIR", "value": "\(accountHome.path)" }
        ]
        """
        return AccountGuide(
            summary: "Claude Code keeps one login per config directory. Pointing CLAUDE_CONFIG_DIR at a directory gives that login its own account, quota, and settings. Agent Notch shows each one separately.",
            steps: [
                .init(title: "Sign in from a terminal", text: "Run these two lines. The browser opens for the login, and Claude Code writes its files into the new directory.", snippet: "export CLAUDE_CONFIG_DIR=\"\(path)\"\nclaude /login"),
                .init(title: "Use it in the terminal", text: "Export the same variable in any shell where this login should be used, or add the export to a shell profile for a dedicated terminal."),
                .init(title: "Use it in an editor", text: "In the Claude Code extension settings, add the variable. A VS Code profile per login keeps the two apart.", snippet: editorSnippet),
                .init(title: "Done", text: "The login appears here as soon as the directory holds a .claude.json.")
            ],
            completionMarker: ".claude.json"
        )
    }
}
