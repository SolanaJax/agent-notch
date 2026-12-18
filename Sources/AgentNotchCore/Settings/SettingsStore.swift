import Foundation

/// Reads and writes the settings file, and the two override files beside it.
/// Everything is plain JSON so a contributor can test a change without a rebuild.
public struct SettingsStore: Sendable {
    public static let defaultDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
        return base.appending(path: "AgentNotch", directoryHint: .isDirectory)
    }()

    public let directory: URL

    public init(directory: URL = SettingsStore.defaultDirectory) {
        self.directory = directory
    }

    public var settingsURL: URL { directory.appending(path: "settings.json") }
    public var modelWindowsURL: URL { directory.appending(path: "model-context-windows.json") }
    public var knownAppsURL: URL { directory.appending(path: "known-apps.json") }

    /// Defaults when the file is missing or unreadable.
    public func load() -> AppSettings {
        loadIfValid() ?? AppSettings()
    }

    /// Defaults when the file is missing; nil when it exists but cannot be read or
    /// does not parse, so a caller can keep what it has instead of resetting. A
    /// half-written hand edit must not become a reset that is then saved over the edit.
    public func loadIfValid() -> AppSettings? {
        read().settings
    }

    /// The settings file as one read saw it: its exact bytes, or that it was missing
    /// or unreadable. A save names the revision it replaces.
    public struct Revision: Sendable, Equatable {
        enum State: Sendable, Equatable {
            case missing
            case unreadable
            /// A file larger than `largestFile`.
            case tooLarge
            case bytes(Data)
        }
        let state: State

        /// Why it could not be read, when the file is larger than `largestFile`.
        public var tooLarge: Bool { state == .tooLarge }
    }

    /// The settings and the revision they came from, from one read of the file.
    /// `settings` is defaults when the file is missing and nil when it is there but
    /// cannot be read or does not parse.
    public func read() -> (settings: AppSettings?, revision: Revision) {
        let revision = Self.revision(of: settingsURL)
        switch revision.state {
        case .missing: return (AppSettings(), revision)
        case .unreadable, .tooLarge: return (nil, revision)
        case .bytes(let data): return (try? JSONDecoder().decode(AppSettings.self, from: data), revision)
        }
    }

    /// The largest file `revision(of:)` reads. No settings file comes near it; a bigger
    /// one is refused as unreadable, never loaded or cut short. Every writer of a file
    /// read this way refuses to write more (`fits`), so the app never writes a file it
    /// would then refuse to read.
    public static let largestFile = 4 * 1024 * 1024

    /// The limit in words, for messages.
    public static let largestFileWords = "\(largestFile / 1024 / 1024) MB"

    /// Whether `data` is small enough for `revision(of:)` to read back.
    public static func fits(_ data: Data) -> Bool {
        data.count <= largestFile
    }

    /// One read of a file. Missing only when the system says there is no such file
    /// (`ENOENT`, also when the folder is not there either, as on a first launch). Any
    /// other answer is unreadable: a folder that may not be searched, a link that leads
    /// nowhere, something that is not a file; and `tooLarge`, a file larger than
    /// `largestFile`. `fileExists` says no to the first three, and a file taken for
    /// missing would be read as empty and written over.
    static func revision(of url: URL) -> Revision {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return Revision(state: errno == ENOENT ? .missing : .unreadable) }
        if info.st_mode & S_IFMT == S_IFLNK, stat(url.path, &info) != 0 { return Revision(state: .unreadable) }
        guard info.st_mode & S_IFMT == S_IFREG else { return Revision(state: .unreadable) }
        guard info.st_size <= largestFile else { return Revision(state: .tooLarge) }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Revision(state: .unreadable) }
        defer { try? handle.close() }
        // One byte past the bound, so a file that grew since the size was looked up is
        // refused too.
        guard let data = try? handle.read(upToCount: largestFile + 1) ?? Data() else { return Revision(state: .unreadable) }
        guard data.count <= largestFile else { return Revision(state: .tooLarge) }
        return Revision(state: .bytes(data))
    }

    /// The bytes of the file at `url` by the same bounded read (`revision(of:)`); nil
    /// when it is missing, cannot be read or is larger than `largestFile`.
    public static func contents(of url: URL) -> Data? {
        guard case .bytes(let data) = revision(of: url).state else { return nil }
        return data
    }

    /// Where a write of the file at `url` goes: the file a link there leads to, so an
    /// atomic write, which puts a new file in place of the name it is given, changes
    /// that file and leaves the link a link.
    static func writeTarget(_ url: URL) -> URL {
        url.resolvingSymlinksInPath()
    }

    public enum SaveError: Error {
        /// The file is there but cannot be read or does not parse.
        case existingFileUnreadable
        /// The file is not the one the caller last read: edited by hand since, or
        /// repaired after a read that did not parse.
        case changedOnDisk
        /// What would be written is larger than `largestFile`, so the app could not read
        /// it back. Nothing was written.
        case tooLarge
        /// What would be written does not read back as what was meant. Nothing was
        /// written.
        case wouldNotReadBack
    }

    /// Run just before `save(_:over:)` looks at the file again, for the self-test to
    /// change it between a read and the write.
    public var beforeSettingsWrite: (@Sendable () -> Void)?

    /// Writes `settings` only over the very file the caller last read, so a hand
    /// edit or a repair made since is not replaced by what the app had in memory.
    /// One made between this check and the rename is not caught. Refused with
    /// `tooLarge`, and nothing written, when the result would be larger than the app
    /// reads (`fits`). Returns the revision written, to pass to the next save.
    @discardableResult
    public func save(_ settings: AppSettings, over revision: Revision) throws -> Revision {
        beforeSettingsWrite?()
        let current = read()
        guard current.settings != nil else { throw SaveError.existingFileUnreadable }
        guard current.revision == revision else { throw SaveError.changedOnDisk }
        let data = try Self.encoded(settings)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: Self.writeTarget(settingsURL), options: .atomic)
        return Revision(state: .bytes(data))
    }

    /// Refuses to write over a file that is there but cannot be read or parsed: the
    /// app falls back to defaults when its launch read fails, and the next change
    /// in Settings used to save those defaults over the person's file.
    public func save(_ settings: AppSettings) throws {
        guard loadIfValid() != nil else { throw SaveError.existingFileUnreadable }
        let data = try Self.encoded(settings)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: Self.writeTarget(settingsURL), options: .atomic)
    }

    /// settings.json as it is written, checked to be small enough to read back.
    private static func encoded(_ settings: AppSettings) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        guard fits(data) else { throw SaveError.tooLarge }
        return data
    }

    /// The answering record (`AnsweringRecord`): the one place that says which logins
    /// the app answers permission prompts for, and whether automatic ending is held off.
    public var answeringURL: URL { directory.appending(path: "answering.json") }

    /// The answering record: empty when there is none, nil when it is there but cannot
    /// be read in the one form it is written in (`AnsweringRecord.decode`), or when it
    /// cannot be told whether it is there (`revision(of:)`).
    public func readAnsweringRecord() -> AnsweringRecord? {
        readAnsweringRecordRevision().record
    }

    /// The answering record and the revision it came from, from one read of the file.
    public func readAnsweringRecordRevision() -> (record: AnsweringRecord?, revision: Revision) {
        let revision = Self.revision(of: answeringURL)
        switch revision.state {
        case .missing: return (AnsweringRecord(), revision)
        case .unreadable, .tooLarge: return (nil, revision)
        case .bytes(let data): return (AnsweringRecord.decode(data), revision)
        }
    }

    /// Run just before `writeAnsweringRecord` looks at the file again, for the
    /// self-test to change it between a read and the write.
    public var beforeAnsweringWrite: (@Sendable () -> Void)?

    /// Writes `record` only over the very record the caller last read, so one written
    /// by hand or by another copy of the app meanwhile, readable or not, is never
    /// replaced by what was not read. Throws `changedOnDisk` when it changed, and
    /// `tooLarge` or `wouldNotReadBack`, with nothing written, when the bytes would not
    /// read back as this record (`fits`, `AnsweringRecord.decode`).
    @discardableResult
    public func writeAnsweringRecord(_ record: AnsweringRecord, over revision: Revision) throws -> Revision {
        beforeAnsweringWrite?()
        let current = Self.revision(of: answeringURL)
        guard current == revision, current.state != .unreadable, current.state != .tooLarge else { throw SaveError.changedOnDisk }
        let data = try record.encoded()
        guard Self.fits(data) else { throw SaveError.tooLarge }
        guard AnsweringRecord.decode(data) == record else { throw SaveError.wouldNotReadBack }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: Self.writeTarget(answeringURL), options: .atomic)
        return Revision(state: .bytes(data))
    }

    public enum NewRecordError: Error {
        /// Every number for the copy is taken.
        case noFreeName
        /// The system refused a step; the number is `errno`.
        case failed(Int32)
    }

    /// "Start a new record": a new empty record, automatic ending held off, written in
    /// place of one that cannot be read. The old file is kept beside it as
    /// `answering.unreadable-N.json`, N the first number free; no file is ever written
    /// over. Returns where the old one went.
    public func startNewAnsweringRecord() throws -> URL {
        let fm = FileManager.default
        // Written whole first, so a folder that cannot be written fails before the old
        // file is moved.
        let fresh = directory.appending(path: "answering.new-\(UUID().uuidString).json")
        try AnsweringRecord(answering: [], endingOff: true).encoded().write(to: fresh)
        defer { try? fm.removeItem(at: fresh) }
        var number = 1
        var aside: URL
        while true {
            aside = directory.appending(path: "answering.unreadable-\(number).json")
            if Self.renameExclusive(answeringURL, to: aside) == 0 { break }
            guard errno == EEXIST else { throw NewRecordError.failed(errno) }
            let (next, overflow) = number.addingReportingOverflow(1)
            guard !overflow else { throw NewRecordError.noFreeName }
            number = next
        }
        guard Self.renameExclusive(fresh, to: answeringURL) == 0 else { throw NewRecordError.failed(errno) }
        return aside
    }

    /// `rename` that fails with `EEXIST` rather than replace a file already at `to`,
    /// in one step, so nothing can slip in between a check and the move.
    static func renameExclusive(_ from: URL, to: URL) -> Int32 {
        renamex_np(from.path, to.path, UInt32(RENAME_EXCL))
    }

    /// Stamp of every file the store reads, the answering record included, for change
    /// detection: which file it is, its access and owner as well as its time and size,
    /// for the entry itself and for what a link leads to, or why it could not be looked
    /// up. A change of permissions alone, or another file of the same size put in its
    /// place, changes what a read gives without changing the time or size.
    public func stamp() -> String {
        [settingsURL, modelWindowsURL, knownAppsURL, answeringURL].map(Self.stamp(of:)).joined(separator: "|")
    }

    /// The stamp of one file: device, file number, mode, owner, group, size and time,
    /// of the entry itself and of what a link there leads to, or why either could not
    /// be looked up.
    static func stamp(of url: URL) -> String {
        func part(_ found: Int32, _ info: stat) -> String {
            guard found == 0 else { return "error \(errno)" }
            let time = info.st_mtimespec
            return "\(info.st_dev):\(info.st_ino):\(info.st_mode):\(info.st_uid):\(info.st_gid):\(info.st_size):\(time.tv_sec).\(time.tv_nsec)"
        }
        var entry = stat(), target = stat()
        let entryPart = part(lstat(url.path, &entry), entry)
        return entryPart + "/" + part(stat(url.path, &target), target)
    }

    /// The model table: bundled defaults, then the override file, then settings.
    public func modelContextWindows(_ settings: AppSettings) -> [String: Int] {
        Self.modelContextWindows(file: fileModelContextWindows(), settings: settings)
    }

    /// Editors and terminals: bundled defaults, then the override file, then settings.
    public func knownApps(_ settings: AppSettings) -> [KnownApp] {
        Self.knownApps(file: fileKnownApps(), settings: settings)
    }

    /// The override file alone, empty when missing, unreadable or larger than
    /// `largestFile`. Callers that run often cache this and merge with the static
    /// functions below.
    public func fileModelContextWindows() -> [String: Int] {
        guard let data = Self.contents(of: modelWindowsURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    public func fileKnownApps() -> [KnownApp] {
        guard let data = Self.contents(of: knownAppsURL) else { return [] }
        return (try? JSONDecoder().decode([KnownApp].self, from: data)) ?? []
    }

    public static func modelContextWindows(file: [String: Int], settings: AppSettings) -> [String: Int] {
        var table = ModelContextWindows.defaults
        table.merge(file) { _, new in new }
        table.merge(settings.models.contextWindows) { _, new in new }
        return table
    }

    public static func knownApps(file: [KnownApp], settings: AppSettings) -> [KnownApp] {
        KnownApps.merge(KnownApps.merge(KnownApps.defaults, file), settings.apps.additional)
    }
}

/// Model ids whose context window differs from the 200k default. Transcripts record
/// the model but not its context size, so this table is the only place that knows.
/// Substrings are version-specific on purpose: `opus-4-5` must not match `opus-5`.
public enum ModelContextWindows {
    public static let fallback = 200_000

    public static let defaults: [String: Int] = [
        "opus-5": 1_000_000, "opus-4-8": 1_000_000, "opus-4-7": 1_000_000, "opus-4-6": 1_000_000,
        "sonnet-5": 1_000_000, "sonnet-4-6": 1_000_000,
        "fable-5": 1_000_000, "mythos-5": 1_000_000, "mythos-preview": 1_000_000,
        "haiku": 200_000
    ]

    /// An explicit long-context tag wins over the family default; the longest
    /// matching substring wins among table entries so `haiku` beats a looser match.
    public static func window(for model: String?, table: [String: Int], fallback: Int = fallback) -> Int {
        guard let model else { return fallback }
        let id = model.lowercased()
        if id.contains("[1m]") || id.hasSuffix("-1m") { return 1_000_000 }
        let matches = table.filter { id.contains($0.key) }
        guard let best = matches.max(by: { $0.key.count < $1.key.count }) else { return fallback }
        return best.value
    }
}
