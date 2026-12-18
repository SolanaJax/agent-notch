import AgentNotchBridgeKit
import Foundation

/// The one place that says which logins the app answers Claude permission prompts
/// for, and whether automatic ending of left-behind editor processes is held off.
/// Kept in `answering.json` in the app's own folder (`SettingsStore.answeringURL`),
/// apart from settings.json, which never carries either, so no edit or restore of
/// settings.json can turn answering on.
///
/// Written in one form only, every field required:
///
///     {
///       "answering" : [
///         { "device" : 16777234, "folder" : "/Users/me/.claude", "inode" : 1234567 }
///       ],
///       "endLingeringProcessesOff" : false,
///       "version" : 1
///     }
///
/// Anything else, an unknown or missing field, a wrong type, another version, a bare
/// list, an entry that is a bare path, cannot be read, and then nothing is answered
/// (`SettingsKeeper`). A missing file is an empty record.
public struct AnsweringRecord: Sendable, Equatable {
    public static let version = 1

    /// One login folder answering is on for: its path as `Bridge.loginFolder` spelled
    /// it at the confirmed Turn on, and which folder on disk it was then (device and
    /// file number). A grant is for that one folder: another folder put at the same
    /// path later is not answered for.
    public struct Entry: Sendable, Hashable {
        public let folder: String
        public let device: UInt64
        public let inode: UInt64

        public init(folder: String, device: UInt64, inode: UInt64) {
            self.folder = folder
            self.device = device
            self.inode = inode
        }

        /// The login as a change was worked out for it; nil when its folder was not there.
        init?(_ login: ClaudeIntegration.Login) {
            guard let identity = login.identity, identity.count == 2 else { return nil }
            self.init(folder: login.folder, device: identity[0], inode: identity[1])
        }

        var identity: [UInt64] { [device, inode] }

        /// The same entry to the letter: every code point of the path, and the same
        /// device and file number. Swift's `==` would also match a path spelled with
        /// other code points.
        public func isExactly(_ other: Entry) -> Bool {
            folder.isExactly(other.folder) && identity == other.identity
        }
    }

    /// Login folders answering is on for.
    public var answering: Set<Entry> = []
    /// Automatic ending turned off in Settings and not turned on there since.
    public var endingOff = false

    public init(answering: Set<Entry> = [], endingOff: Bool = false) {
        self.answering = answering
        self.endingOff = endingOff
    }

    /// Whether `answering` lists the login at `home`: an entry whose path is that
    /// folder spelled as the folder's own path is now, and whose device and file number
    /// are that folder's now. So an entry whose path has since come to lead to another
    /// folder, through a link made later or another folder put in its place, lists
    /// neither folder: nothing carries answering from the folder turned on to another
    /// one. A login moved, or put back from a copy, needs Turn on again.
    public static func lists(_ answering: Set<Entry>, home: String) -> Bool {
        grant(answering, home: home) != nil
    }

    /// The entry that lists the login at `home` (`lists`); nil when none does.
    public static func grant(_ answering: Set<Entry>, home: String) -> Entry? {
        let folder = Bridge.loginFolder(home)
        guard let now = Bridge.folderIdentity(home) else { return nil }
        return answering.sorted(by: order).first { entry in
            IntegrationSettings.standardized(entry.folder).isExactly(folder) && entry.identity == now
        }
    }

    /// Whether `grant`, the entry a prompt was held under, still answers it: `answering`
    /// holds that very entry (`Entry.isExactly`), the folder at its path is still that
    /// folder, and it still lists the login at `home`. A later grant for another folder
    /// at that path, or for that path with another identity, is not it.
    public static func stillGrants(_ answering: Set<Entry>, _ grant: Entry, home: String) -> Bool {
        answering.contains { $0.isExactly(grant) } && Bridge.folderIdentity(grant.folder) == grant.identity && lists([grant], home: home)
    }

    /// Entries no login in `homes` is listed by: a folder moved, gone, now a link, or
    /// another folder in its place. Settings shows them so they can still be taken out.
    public static func unmatched(_ answering: Set<Entry>, homes: [String]) -> [Entry] {
        answering.filter { entry in !homes.contains { lists([entry], home: $0) } }.sorted(by: Self.order)
    }

    /// Every entry naming the login at `home` taken out: the same folder now, or the
    /// same path to the letter (`Bridge.namesLogin`), so an entry whose folder is gone,
    /// or that a link leads elsewhere now, can still be removed.
    public mutating func remove(_ home: String) {
        answering = answering.filter { !Bridge.namesLogin($0.folder, home) }
    }

    /// The login at `home` turned on, as its folder is now; nothing when there is no
    /// folder there.
    public mutating func add(_ home: String) {
        if let entry = Entry(ClaudeIntegration.Login(home: home)) { add(entry) }
    }

    /// `entry` turned on, entered as given: the folder a change was worked out for
    /// (`ClaudeIntegration.Login`), not looked up again. An entry with the same path,
    /// to Swift or to the letter, or for the same folder on disk, gives way to it, so the
    /// record never holds two entries the reader would refuse together.
    public mutating func add(_ entry: Entry) {
        answering = answering.filter { $0.folder != entry.folder && $0.identity != entry.identity }
        answering.insert(entry)
    }

    private static func order(_ a: Entry, _ b: Entry) -> Bool {
        (a.folder, a.device, a.inode) < (b.folder, b.device, b.inode)
    }

    // MARK: File form

    private enum Key: String, CaseIterable, CodingKey {
        case version
        case answering
        case endLingeringProcessesOff
    }

    private enum EntryKey: String, CaseIterable, CodingKey {
        case folder
        case device
        case inode
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { nil }
    }

    /// Exactly the fields `keys` names, each once: a misspelt or extra one means the
    /// file is not what this build wrote, so nothing in it is taken.
    private static func requireFields<K: CodingKey & CaseIterable & RawRepresentable>(_ decoder: Decoder, _ keys: K.Type) throws where K.RawValue == String {
        let names = try decoder.container(keyedBy: AnyKey.self).allKeys.map(\.stringValue)
        guard names.count == K.allCases.count, Set(names) == Set(K.allCases.map(\.rawValue)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unexpected fields"))
        }
    }

    private struct StoredEntry: Codable {
        let folder: String
        let device: UInt64
        let inode: UInt64

        init(_ entry: Entry) {
            folder = entry.folder
            device = entry.device
            inode = entry.inode
        }

        init(from decoder: Decoder) throws {
            try AnsweringRecord.requireFields(decoder, EntryKey.self)
            let c = try decoder.container(keyedBy: EntryKey.self)
            folder = try c.decode(String.self, forKey: .folder)
            device = try c.decode(UInt64.self, forKey: .device)
            inode = try c.decode(UInt64.self, forKey: .inode)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: EntryKey.self)
            try c.encode(folder, forKey: .folder)
            try c.encode(device, forKey: .device)
            try c.encode(inode, forKey: .inode)
        }
    }

    private struct Stored: Codable {
        let version: Int
        let answering: [StoredEntry]
        let endLingeringProcessesOff: Bool

        init(_ record: AnsweringRecord) {
            version = AnsweringRecord.version
            answering = record.answering.sorted(by: AnsweringRecord.order).map(StoredEntry.init)
            endLingeringProcessesOff = record.endingOff
        }

        init(from decoder: Decoder) throws {
            try AnsweringRecord.requireFields(decoder, Key.self)
            let c = try decoder.container(keyedBy: Key.self)
            version = try c.decode(Int.self, forKey: .version)
            answering = try c.decode([StoredEntry].self, forKey: .answering)
            endLingeringProcessesOff = try c.decode(Bool.self, forKey: .endLingeringProcessesOff)
        }
    }

    /// One entry to the letter: every code point of its path, and its folder.
    private struct ExactEntry: Hashable {
        let path: [Unicode.Scalar]
        let device: UInt64
        let inode: UInt64
    }

    /// The record in `data`, or nil when it is not exactly the form above, with every
    /// path a full path. A key written twice anywhere is refused first, by the
    /// installer's strict reader (`OrderedJSON.parse`): Foundation's decoder would
    /// quietly keep one copy, so a second "answering" could turn a login on that the
    /// first leaves out. So is a list with two entries whose paths Swift counts as equal
    /// but that differ, in spelling, such as é written as one code point and as e plus
    /// an accent, or in the folder they name: the set would keep one of them, and which
    /// is not up to the file. The same entry written twice, to the letter, says nothing
    /// more and is kept once.
    public static func decode(_ data: Data) -> AnsweringRecord? {
        guard (try? OrderedJSON.parse(data)) != nil,
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.version == version,
              stored.answering.allSatisfy({ $0.folder.hasPrefix("/") }) else { return nil }
        let exact = Set(stored.answering.map { ExactEntry(path: Array($0.folder.unicodeScalars), device: $0.device, inode: $0.inode) })
        guard exact.count == Set(stored.answering.map(\.folder)).count else { return nil }
        let entries = stored.answering.map { Entry(folder: $0.folder, device: $0.device, inode: $0.inode) }
        return AnsweringRecord(answering: Set(entries), endingOff: stored.endLingeringProcessesOff)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Stored(self))
    }
}
