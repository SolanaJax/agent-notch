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

    /// Defaults when the file is missing; nil when it exists but does not parse, so a
    /// caller can keep what it has instead of resetting. A half-written hand edit
    /// must not become a reset that is then saved over the edit.
    public func loadIfValid() -> AppSettings? {
        guard let data = try? Data(contentsOf: settingsURL) else { return AppSettings() }
        return try? JSONDecoder().decode(AppSettings.self, from: data)
    }

    public func save(_ settings: AppSettings) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(settings).write(to: settingsURL, options: .atomic)
    }

    /// Modification stamp of every file the store reads, for change detection.
    public func stamp() -> String {
        [settingsURL, modelWindowsURL, knownAppsURL].map { url in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0):\(values?.fileSize ?? 0)"
        }.joined(separator: "|")
    }

    /// The model table: bundled defaults, then the override file, then settings.
    public func modelContextWindows(_ settings: AppSettings) -> [String: Int] {
        Self.modelContextWindows(file: fileModelContextWindows(), settings: settings)
    }

    /// Editors and terminals: bundled defaults, then the override file, then settings.
    public func knownApps(_ settings: AppSettings) -> [KnownApp] {
        Self.knownApps(file: fileKnownApps(), settings: settings)
    }

    /// The override file alone, empty when missing or unreadable. Callers that run
    /// often cache this and merge with the static functions below.
    public func fileModelContextWindows() -> [String: Int] {
        guard let data = try? Data(contentsOf: modelWindowsURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    public func fileKnownApps() -> [KnownApp] {
        guard let data = try? Data(contentsOf: knownAppsURL) else { return [] }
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
