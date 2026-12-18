import Darwin
import Foundation

/// An editor's agent process kept running for a conversation its window has moved
/// on from, quiet long enough to be ended. The scanner lists one only while the
/// setting is on and every check in `SessionScanner` holds.
public struct LingeringProcess: Sendable, Hashable {
    public let pid: pid_t
    public let parentPID: pid_t
    public let startTime: Date
    public let sessionID: String
    public let workspace: String
    /// The latest sign of life: the transcript's last record or write, or the
    /// harness's own last word on the session.
    public let quietSince: Date
    /// The files the session was judged idle and off screen on: the transcript, the
    /// harness's record and the editor state, with their modification dates as read,
    /// `Date.distantPast` for one that was not there. Any of them moving, appearing or
    /// going since means something happened, and the process is left alone.
    public let evidence: [String: Date]
    /// The session's id on the card, as a listing of background sessions names it.
    public let rowID: String
    /// Claude Code's own record of the session, `sessions/<pid>.json`, and the start
    /// time it gave, as the scan read them. Read again right before the signal.
    public let record: URL?
    public let recordedStart: Date?

    public init(pid: pid_t, parentPID: pid_t, startTime: Date, sessionID: String, workspace: String, quietSince: Date, evidence: [String: Date] = [:], rowID: String? = nil, record: URL? = nil, recordedStart: Date? = nil) {
        self.pid = pid
        self.parentPID = parentPID
        self.startTime = startTime
        self.sessionID = sessionID
        self.workspace = workspace
        self.quietSince = quietSince
        self.evidence = evidence
        self.rowID = rowID ?? "claude:\(sessionID)"
        self.record = record
        self.recordedStart = recordedStart
    }

    /// Asks the process to exit with SIGTERM, which lets the harness finish writing
    /// its transcript, so the conversation can be resumed later. Every check is made
    /// here, in this order, on this thread, with nothing awaited between the first
    /// and the signal, so nothing can change unseen while it waits:
    /// 1. Claude Code's record, read again, still names this session and pid, still
    ///    calls it idle, and still gives the start time the scan read, close to the
    ///    kernel's start time for the pid. A record with no start time never allows
    ///    this: without it a later process given the same pid cannot be told apart.
    /// 2. Every file of the evidence is as the scan read it (`isUnchanged`).
    /// 3. No shell runs under the process, and that can be told: a command started
    ///    since the scan means it is in use.
    /// 4. The signal goes only while the pid still names the same process under the
    ///    same parent (`ProcessInfoReader.signal`).
    @discardableResult
    public func end() -> Bool {
        guard recordStillIdle, !evidence.isEmpty, isUnchanged, ProcessInfoReader.runsShell(under: pid) == false else { return false }
        return ProcessInfoReader.signal(pid, parent: parentPID, startedAt: startTime, signal: SIGTERM)
    }

    /// `inUse` first, which may wait on the app's state, then `end()`, so the file,
    /// record and shell checks come after everything awaited, right before the signal.
    /// The checks block, so this is meant to run off the main thread, with `inUse`
    /// hopping back to wherever the app's state lives.
    public func end(unlessInUse inUse: @Sendable () async -> Bool) async -> Bool {
        guard await !inUse() else { return false }
        return end()
    }

    /// Check 1 of `end()`.
    var recordStillIdle: Bool {
        guard let record, let recordedStart,
              let read = ClaudeProvider.readRecord(record), read.sessionID == sessionID,
              read.process.pid == pid, read.process.idleSince != nil,
              let started = read.process.startedAt, started == recordedStart else { return false }
        return abs(startTime.timeIntervalSince(started)) < SessionScanner.registryStartTolerance
    }

    /// Whether anything the app has heard since the scan shows the session in use:
    /// a lifecycle event or status line that is new since `scanned`, or one that
    /// shows activity at all (`SessionEvidenceStore.showsActivity`), or a listing of
    /// it as a background session.
    public func isInUse(evidence latest: SessionEvidenceStore, scanned: SessionEvidenceStore, listed: [AgentSession], now: Date) -> Bool {
        !latest.allowsEnding(sessionID, since: scanned, now: now) || listed.contains { $0.id == rowID }
    }

    /// Every file of the evidence is as it was read: there with the same date, or
    /// still not there.
    public var isUnchanged: Bool {
        evidence.allSatisfy { path, seen in (Self.modificationDate(of: path) ?? .distantPast) == seen }
    }

    public static func modificationDate(of path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }
}
