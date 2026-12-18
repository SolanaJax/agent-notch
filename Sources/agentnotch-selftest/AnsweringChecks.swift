import AgentNotchBridgeKit
import AgentNotchCore
import Darwin
import Foundation

/// The answering record (`AnsweringRecord`), the one place that says which logins the
/// app answers permission prompts for, held by `SettingsKeeper`, on temporary folders
/// only. Every way the earlier two-places design failed is restated here for the one
/// record, and a run of random event sequences checks the two promises after every
/// step: nothing is answered for a login unless its latest grant came after its latest
/// stop, and a restart never answers for a login, or ends processes, that the quit
/// question did not name.
@MainActor func runAnsweringChecks() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("agentnotch-answering-\(UUID().uuidString)")
    try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { removeUnlocked(root) }
    let a = testLogin("answer-a"), b = testLogin("answer-b"), c = testLogin("answer-c")
    var made = 0
    func store(settings: String? = nil, record: AnsweringRecord? = AnsweringRecord()) -> SettingsStore {
        made += 1
        let store = SettingsStore(directory: root.appendingPathComponent("s\(made)"))
        try? fm.createDirectory(at: store.directory, withIntermediateDirectories: true)
        if let settings { try? Data(settings.utf8).write(to: store.settingsURL) }
        if let record { try? record.encoded().write(to: store.answeringURL) }
        return store
    }
    func record(_ logins: [String], endingOff: Bool = false) -> AnsweringRecord {
        var record = AnsweringRecord(endingOff: endingOff)
        for login in logins { record.add(login) }
        return record
    }
    // A hand edit, written in place as an editor saving over the file would.
    func handEdit(_ store: SettingsStore, _ text: String) { try? Data(text.utf8).write(to: store.answeringURL) }
    func handEdit(_ store: SettingsStore, _ value: AnsweringRecord) { try? value.encoded().write(to: store.answeringURL) }
    func bytes(_ store: SettingsStore) -> Data? { fm.contents(atPath: store.answeringURL.path) }
    func lock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path) }
    func unlock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path) }
    func settingsNaming(_ logins: [String]) -> String {
        #"{"integrations":{"claudeAnswering":[\#(logins.map { "\"\($0)\"" }.joined(separator: ","))]}}"#
    }
    // One entry as the file spells it; `of` takes the device and file number of the
    // folder at that path now.
    func entry(_ path: String, device: UInt64 = 1, inode: UInt64 = 2) -> String {
        #"{"folder":"\#(path)","device":\#(device),"inode":\#(inode)}"#
    }
    func entry(_ path: String, of folder: String) -> String {
        let identity = Bridge.folderIdentity(folder) ?? [0, 0]
        return entry(path, device: identity[0], inode: identity[1])
    }

    // MARK: The one form

    let sample = record([a, b], endingOff: true)
    let written = (try? sample.encoded()).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    expect(AnsweringRecord.decode(Data(written.utf8)) == sample && written.contains("\"version\" : 1") && written.contains("\"endLingeringProcessesOff\" : true") && written.contains("\"answering\" : ["),
           "The answering record is written in its one form, every field there, and reads back the same")
    expect(store(record: nil).readAnsweringRecord() == AnsweringRecord(), "No record file is an empty record: nothing answered, and automatic ending not held off")
    let list = #""answering":[\#(entry(a, of: a))]"#
    let cannotRead: [(String, String)] = [
        ("an empty object", "{}"),
        ("a misspelt field", #"{"version":1,"answring":[\#(entry(a, of: a))],"endLingeringProcessesOff":false}"#),
        ("a missing field", #"{"version":1,\#(list)}"#),
        ("a bare list", #"[\#(entry(a, of: a))]"#),
        ("an entry that is a bare path, as no build ever wrote", #"{"version":1,"answering":["\#(a)"],"endLingeringProcessesOff":false}"#),
        ("an entry with no device", #"{"version":1,"answering":[{"folder":"\#(a)","inode":2}],"endLingeringProcessesOff":false}"#),
        ("an entry with no file number", #"{"version":1,"answering":[{"folder":"\#(a)","device":1}],"endLingeringProcessesOff":false}"#),
        ("an entry with an extra field", #"{"version":1,"answering":[{"folder":"\#(a)","device":1,"inode":2,"note":"x"}],"endLingeringProcessesOff":false}"#),
        ("an entry with a misspelt field", #"{"version":1,"answering":[{"folder":"\#(a)","device":1,"inod":2}],"endLingeringProcessesOff":false}"#),
        ("an entry whose device is text", #"{"version":1,"answering":[{"folder":"\#(a)","device":"1","inode":2}],"endLingeringProcessesOff":false}"#),
        ("an entry whose file number is below zero", #"{"version":1,"answering":[{"folder":"\#(a)","device":1,"inode":-2}],"endLingeringProcessesOff":false}"#),
        ("an entry whose file number is a fraction", #"{"version":1,"answering":[{"folder":"\#(a)","device":1,"inode":2.5}],"endLingeringProcessesOff":false}"#),
        ("an entry whose folder is null", #"{"version":1,"answering":[{"folder":null,"device":1,"inode":2}],"endLingeringProcessesOff":false}"#),
        ("an entry with its folder written twice", #"{"version":1,"answering":[{"folder":"/x","folder":"\#(a)","device":1,"inode":2}],"endLingeringProcessesOff":false}"#),
        ("one path twice, for two different folders", #"{"version":1,"answering":[\#(entry(a, of: a)),\#(entry(a, device: 7, inode: 8))],"endLingeringProcessesOff":false}"#),
        ("the version as text", #"{"version":"1",\#(list),"endLingeringProcessesOff":false}"#),
        ("the version as true", #"{"version":true,\#(list),"endLingeringProcessesOff":false}"#),
        ("another version", #"{"version":2,\#(list),"endLingeringProcessesOff":false}"#),
        ("the list as text", #"{"version":1,"answering":"\#(a)","endLingeringProcessesOff":false}"#),
        ("a number in the list", #"{"version":1,"answering":[1],"endLingeringProcessesOff":false}"#),
        ("a path that is not a full path", #"{"version":1,"answering":[\#(entry("claude"))],"endLingeringProcessesOff":false}"#),
        ("the switch as text", #"{"version":1,\#(list),"endLingeringProcessesOff":"no"}"#),
        ("the switch as a number", #"{"version":1,\#(list),"endLingeringProcessesOff":0}"#),
        ("a field set to null", #"{"version":1,"answering":null,"endLingeringProcessesOff":false}"#),
        ("an extra field", #"{"version":1,\#(list),"endLingeringProcessesOff":false,"note":"x"}"#),
        ("the earlier stop record's form", #"{"answeringStopped":[\#(entry(a, of: a))],"endLingeringProcessesOff":true}"#),
        ("settings.json's contents", settingsNaming([a])),
        ("null", "null"),
        ("nothing in it", ""),
        ("half a record", #"{"version":1,\#(list)"#),
        ("the list written twice, the second naming a login", #"{"version":1,"answering":[],"answering":[\#(entry(a, of: a))],"endLingeringProcessesOff":false}"#),
        ("the version written twice", #"{"version":1,"version":1,\#(list),"endLingeringProcessesOff":false}"#),
        ("one folder in the list twice, é spelled as one code point and as e and an accent", #"{"version":1,"answering":[\#(entry("\(a)/caf\u{E9}")),\#(entry("\(a)/cafe\u{301}"))],"endLingeringProcessesOff":false}"#),
        ("the same two spellings written as escapes", #"{"version":1,"answering":[\#(entry(#"\#(a)/caf\u00e9"#)),\#(entry(#"\#(a)/cafe\u0301"#))],"endLingeringProcessesOff":false}"#)
    ]
    for (name, text) in cannotRead {
        let file = store(settings: #"{"apps":{"endLingeringProcesses":true}}"#, record: record([a]))
        let keeper = SettingsKeeper(store: file)
        let endingWasOn = keeper.settings.apps.endLingeringProcesses
        handEdit(file, text)
        keeper.reload()
        let launched = SettingsKeeper(store: file)
        let endingHeld = !keeper.endsLingeringProcesses && !launched.endsLingeringProcesses && keeper.settings.apps.endLingeringProcesses && launched.settings.apps.endLingeringProcesses
        expect(file.readAnsweringRecord() == nil && !keeper.answers(home: a) && !keeper.recordReadable && keeper.problem != nil && launched.answering.isEmpty && !launched.recordReadable && endingWasOn && endingHeld,
               "A record with \(name) cannot be read: nothing is answered and automatic ending does not run, its setting kept, while running or after a restart, and Settings says so")
    }
    let repeated = store(record: nil)
    let folderA = Bridge.loginFolder(a), folderB = Bridge.loginFolder(b)
    handEdit(repeated, #"{"version":1,"answering":[\#(entry(folderA, of: a)),\#(entry(folderB, of: b)),\#(entry(folderA, of: a))],"endLingeringProcessesOff":false}"#)
    let repeatedKeeper = SettingsKeeper(store: repeated)
    repeatedKeeper.stopAnswering(home: b)
    let repeatedText = bytes(repeated).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    expect(repeatedKeeper.answers(home: a) && !repeatedKeeper.answers(home: b) && repeated.readAnsweringRecord() == record([a])
           && repeatedText.components(separatedBy: folderA).count == 2,
           "The same entry written twice to the letter is read as one entry, and the next write keeps it once")
    let twoDifferent = #"{"version":1,"answering":[\#(entry("\(a)/caf\u{E9}")),\#(entry("\(a)/cafe"))],"endLingeringProcessesOff":false}"#
    expect(AnsweringRecord.decode(Data(twoDifferent.utf8))?.answering.count == 2, "Two entries that differ only by an accent are two entries")

    let closed = store(settings: #"{"apps":{"endLingeringProcesses":true}}"#, record: record([a]))
    try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.answeringURL.path)
    let closedKeeper = SettingsKeeper(store: closed)
    let closedRead = closed.readAnsweringRecord()
    let closedUse = (answers: closedKeeper.answers(home: a), ends: closedKeeper.endsLingeringProcesses)
    try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: closed.answeringURL.path)
    expect(closedRead == nil && !closedUse.answers && !closedUse.ends && closedKeeper.settings.apps.endLingeringProcesses,
           "A record the app may not open cannot be read: nothing is answered and automatic ending does not run, its setting kept")

    // MARK: settings.json has no say

    let handOn = store(settings: "{}")
    let handOnKeeper = SettingsKeeper(store: handOn)
    try? Data(settingsNaming([a]).utf8).write(to: handOn.settingsURL)
    handOnKeeper.reload()
    expect(!handOnKeeper.answers(home: a) && !SettingsKeeper(store: handOn).answers(home: a),
           "A login put in settings.json by hand, under the old answering key, is not answered for, while running or after a restart")

    let restoredSettings = store(settings: settingsNaming([a]), record: record([a]))
    let oldSettings = fm.contents(atPath: restoredSettings.settingsURL.path)
    let restoreKeeper = SettingsKeeper(store: restoredSettings)
    restoreKeeper.stopAnswering(home: a)
    var louder = restoreKeeper.settings
    louder.notices.sound = true
    restoreKeeper.edit(louder)
    restoreKeeper.save()
    try? oldSettings?.write(to: restoredSettings.settingsURL)
    restoreKeeper.reload()
    expect(!restoreKeeper.answers(home: a) && !SettingsKeeper(store: restoredSettings).answers(home: a),
           "Restoring an old settings.json that had answering on, after a stop, turns nothing back on, while running or after a restart")

    let conflicted = store(settings: settingsNaming([a]), record: record([a]))
    let conflictKeeper = SettingsKeeper(store: conflicted)
    try? Data(#"{"notices":{"sound":true},"integrations":{"claudeAnswering":["\#(a)"]}}"#.utf8).write(to: conflicted.settingsURL)
    let conflictOutcome = conflictKeeper.stopAnswering(home: a)
    conflictKeeper.reload()
    expect(conflictOutcome == nil && !conflictKeeper.answers(home: a) && conflictKeeper.settings.notices.sound
           && conflicted.readAnsweringRecord()?.answering.isEmpty == true && !SettingsKeeper(store: conflicted).answers(home: a),
           "Stop answering, then a reload of a settings.json edited meanwhile: the edit is taken, and the login stays stopped, also after a restart")

    let quitting = store(record: record([a]))
    SettingsKeeper(store: quitting).stopAnswering(home: a)
    expect(!SettingsKeeper(store: quitting).answers(home: a), "Quitting right after Stop answering, before any pause, loses nothing: the stop is in the record already")

    // MARK: One entry at a time, over the record as it is on disk

    let pair = store(record: record([a, b]))
    let pairKeeper = SettingsKeeper(store: pair)
    handEdit(pair, record([a]))
    pairKeeper.stopAnswering(home: a)
    expect(!pairKeeper.answers(home: a) && !pairKeeper.answers(home: b) && pair.readAnsweringRecord()?.answering.isEmpty == true,
           "Two logins answering, one taken out of the record by hand and the other stopped here before a reload: neither answers, and the one taken out is not written back")

    let restoring = store(record: record([a]))
    let restoringKeeper = SettingsKeeper(store: restoring)
    handEdit(restoring, record([a, b, c]))
    restoringKeeper.stopAnswering(home: b)
    expect(restoring.readAnsweringRecord() == record([a, c]) && restoringKeeper.answers(home: a) && restoringKeeper.answers(home: c) && !restoringKeeper.answers(home: b),
           "A record restored while the app runs, then one login stopped: only that entry is taken out, and the rest stay as restored")

    let edited = store(record: record([a, b]))
    let editedKeeper = SettingsKeeper(store: edited)
    let stampBefore = edited.stamp()
    handEdit(edited, record([b]))
    editedKeeper.reload()
    expect(stampBefore != edited.stamp() && !editedKeeper.answers(home: a) && editedKeeper.answers(home: b),
           "A record edited on disk while the app runs is picked up at the next reload, which its stamp starts")

    let turning = store(record: record([a, b]))
    let turningKeeper = SettingsKeeper(store: turning)
    handEdit(turning, record([a]))
    let turnedOn = turnOnAnswering(turningKeeper, home: c, ticket: turningKeeper.stops.ticket)
    expect(turnedOn == nil && turning.readAnsweringRecord() == record([a, c]) && !turningKeeper.answers(home: b),
           "Turn on finishing while the record changed on disk: that login is added, and a login taken out there stays out")

    let racing = store(record: AnsweringRecord())
    let racingKeeper = SettingsKeeper(store: racing)
    let early = racingKeeper.stops.ticket
    racingKeeper.stopAnswering(home: b)
    expect(turnOnAnswering(racingKeeper, home: a, ticket: early) != nil && !racingKeeper.answers(home: a) && racing.readAnsweringRecord()?.answering.isEmpty == true,
           "A Turn on that began before a stop cannot answer when it finishes")
    expect(turnOnAnswering(racingKeeper, home: a, ticket: racingKeeper.stops.ticket) == nil && racingKeeper.answers(home: a) && SettingsKeeper(store: racing).answers(home: a),
           "A Turn on begun after the stop answers, also after a restart")

    // MARK: Links

    let links = root.appendingPathComponent("links")
    func path(_ name: String) -> String { links.appendingPathComponent(name).path }
    func request(from home: String, id: String) -> ApprovalRequest? {
        let line = #"{"v":1,"kind":"hook","home":"\#(home)","sentAt":1,"reply":true,"id":"\#(id)","fields":{"session_id":"s"},"request":{"kind":"permission","tool":"Bash","input":{"command":"ls"},"folder":"/w","complete":true}}"#
        return BridgeRequest.decode(Data(line.utf8)).map { ApprovalRequest($0, receivedAt: .now) }
    }
    // As the app holds a request: by the record read at that moment.
    func held(_ keeper: SettingsKeeper, from home: String) -> Bool {
        request(from: home, id: "h").map { ApprovalGate.shouldHold($0, answering: keeper.answeringNow, front: .elsewhere) } ?? false
    }
    // A request held for the card, with the grant the record read then gives it (as the
    // app holds one), then Allow once clicked, by the record read at the click.
    func clicked(_ keeper: SettingsKeeper, from home: String, id: String) -> (sent: Bool, decision: Bridge.Decision?) {
        guard let request = request(from: home, id: id) else { return (true, nil) }
        let broker = ApprovalBroker(), reply = RecordingReply()
        let grant = ApprovalGate.grant(for: request, answering: keeper.answeringNow, front: .elsewhere)
        let answering = keeper.answeringNow
        let sent = blocking {
            _ = await broker.hold(request, reply: reply, grant: grant)
            return await broker.answer(.allowOnce, id: request.id, home: request.home, sessionID: request.sessionID, answering: answering)
        }
        return (sent, reply.decisions.first?.0)
    }
    for name in ["x", "y", "z"] { try? fm.createDirectory(atPath: path(name), withIntermediateDirectories: true) }
    let aliased = store(record: record([path("x"), path("y")]))
    let aliasKeeper = SettingsKeeper(store: aliased)
    aliasKeeper.stopAnswering(home: path("x"))
    expect(aliasKeeper.answers(home: path("y")) && !aliasKeeper.answers(home: path("x")), "Stopping one login leaves another answering")
    try? fm.removeItem(atPath: path("y"))
    try? fm.createSymbolicLink(atPath: path("y"), withDestinationPath: path("x"))
    aliasKeeper.reload()
    let aliasClick = clicked(aliasKeeper, from: path("x"), id: "alias")
    let aliasRestart = SettingsKeeper(store: aliased)
    expect(!held(aliasKeeper, from: path("x")) && !held(aliasKeeper, from: path("y")) && !aliasKeeper.answers(home: path("x")) && !aliasKeeper.answers(home: path("y"))
           && !aliasClick.sent && aliasClick.decision == Bridge.Decision.none && !aliasRestart.answers(home: path("x")),
           "A stopped login is not answered for through another entry made a link to it after the stop: not held, a click allows nothing, also after a restart")
    expect(AnsweringRecord.unmatched(aliasKeeper.answering, homes: [path("x")]).count == 1,
           "Settings lists the entry that now leads to another folder, so it can still be taken out")
    try? fm.createSymbolicLink(atPath: path("w"), withDestinationPath: path("z"))
    let linkedFirst = store(record: nil)
    handEdit(linkedFirst, #"{"version":1,"answering":[\#(entry(Bridge.loginFolder(path("z")), of: path("z"))),\#(entry(path("w"), of: path("z")))],"endLingeringProcessesOff":false}"#)
    let linkedKeeper = SettingsKeeper(store: linkedFirst)
    linkedKeeper.stopAnswering(home: path("z"))
    let linkedClick = clicked(linkedKeeper, from: path("w"), id: "before")
    expect(linkedFirst.readAnsweringRecord()?.answering.isEmpty == true && !held(linkedKeeper, from: path("z")) && !held(linkedKeeper, from: path("w")) && !linkedClick.sent,
           "With the link there before the stop, the stop takes out every entry that is that folder")

    // MARK: What acts reads the record at that moment

    let untimed = store(settings: #"{"apps":{"endLingeringProcesses":true}}"#, record: record([a, b]))
    let untimedKeeper = SettingsKeeper(store: untimed)
    let untimedBefore = untimedKeeper.answers(home: b) && untimedKeeper.endsLingeringProcesses
    handEdit(untimed, record([a], endingOff: true))
    let untimedClick = clicked(untimedKeeper, from: b, id: "untimed")
    expect(untimedBefore && !untimedKeeper.answers(home: b) && !held(untimedKeeper, from: b) && !untimedClick.sent && untimedClick.decision == Bridge.Decision.none
           && !untimedKeeper.endsLingeringProcesses && untimedKeeper.answers(home: a),
           "The record changed on disk with no timer tick: the very next use follows the file, so B is not held, a click on Allow for it sends no allow, and automatic ending does not run")
    handEdit(untimed, record([a, b]))
    expect(untimedKeeper.answers(home: b) && held(untimedKeeper, from: b) && untimedKeeper.endsLingeringProcesses,
           "Put back on disk with no timer tick, the next use follows the file again")
    lock(untimed)
    untimedKeeper.stopAnswering(home: b)
    handEdit(untimed, record([a, b]))
    let untimedWaiting = untimedKeeper.answers(home: b)
    unlock(untimed)
    expect(!untimedWaiting, "A stop not yet written still applies on top of the record read at the moment of use")
    let garbledNow = store(settings: #"{"apps":{"endLingeringProcesses":true}}"#, record: record([a]))
    let unreadableNowKeeper = SettingsKeeper(store: garbledNow)
    handEdit(garbledNow, "not a record")
    let unreadableClick = clicked(unreadableNowKeeper, from: a, id: "unreadable")
    expect(!unreadableNowKeeper.answers(home: a) && !held(unreadableNowKeeper, from: a) && !unreadableClick.sent && !unreadableNowKeeper.endsLingeringProcesses
           && unreadableNowKeeper.recordReadable,
           "A record that cannot be read at the moment of use answers nothing and ends nothing, though Settings has not read it yet")

    // MARK: What is only shown never reads the record

    var reads = 0
    var sources = AnsweringLogins()
    sources.shown = granted([a])
    let question = BridgeMessage(kind: .hook, home: a, sentAt: .now, fields: [
        "hook_event_name": .text("PermissionRequest"),
        "tool_name": .text("AskUserQuestion"),
        "session_id": .text("s")
    ])
    let unset = sources.deciding
    sources.current = {
        reads += 1
        return granted([b])
    }
    let labelled = sources.goToClaude(question)
    let readsForLabel = reads
    let deciding = sources.deciding
    expect(unset.isEmpty, "With no way to read the record, nothing is held or answered, whatever the copy last brought in line lists")
    expect(labelled?.kind == .question && readsForLabel == 0 && deciding == granted([b]) && reads == 1,
           "The waiting notice's label goes by the copy and reads nothing from disk; holding and answering read the record each time")

    // MARK: A record that cannot be read

    let junk = Data("not a record".utf8)
    let repairing = store(record: record([a, b]))
    let repairKeeper = SettingsKeeper(store: repairing)
    repairKeeper.stopAnswering(home: a)
    handEdit(repairing, "not a record")
    repairKeeper.reload()
    let repaired = repairKeeper.finished(.answering, .repair, login: .init(home: b), ticket: repairKeeper.stops.ticket)
    expect(repaired == nil && bytes(repairing) == junk && !repairKeeper.answers(home: a) && !repairKeeper.answers(home: b),
           "Repair with a record that cannot be read leaves the file exactly as it is, and nothing is answered")
    let refused = turnOnAnswering(repairKeeper, home: b, ticket: repairKeeper.stops.ticket)
    expect(refused != nil && bytes(repairing) == junk && !repairKeeper.answers(home: b),
           "Turn on with a record that cannot be read is refused with a reason, and the file is left exactly as it is")
    repairKeeper.stopAnswering(home: b)
    repairKeeper.flush()
    expect(bytes(repairing) == junk && repairKeeper.unsavedChanges.contains { $0.contains(b) },
           "Stop answering with a record that cannot be read leaves the file alone, and the stop is named as not saved")
    let firstAside = repairing.directory.appendingPathComponent("answering.unreadable-1.json")
    let secondAside = repairing.directory.appendingPathComponent("answering.unreadable-2.json")
    let thirdAside = repairing.directory.appendingPathComponent("answering.unreadable-3.json")
    try? Data("first".utf8).write(to: firstAside)
    try? Data("second".utf8).write(to: secondAside)
    let started = repairKeeper.startNewRecord()
    expect(started == nil && fm.contents(atPath: thirdAside.path) == junk && fm.contents(atPath: firstAside.path) == Data("first".utf8) && fm.contents(atPath: secondAside.path) == Data("second".utf8)
           && repairing.readAnsweringRecord() == AnsweringRecord(answering: [], endingOff: true) && repairKeeper.recordReadable && repairKeeper.answering.isEmpty
           && repairKeeper.unsavedChanges.isEmpty && repairKeeper.problem == nil,
           "Start a new record keeps the unreadable file under the first free name, writes over no earlier copy, and starts an empty record with automatic ending off: nothing is answered")
    expect(turnOnAnswering(repairKeeper, home: b, ticket: repairKeeper.stops.ticket) == nil && repairKeeper.answers(home: b) && !repairKeeper.answers(home: a)
           && SettingsKeeper(store: repairing).answers(home: b),
           "After that, Turn on answers for that login only, also after a restart")
    let lockedStart = store(record: record([a]))
    let lockedStartKeeper = SettingsKeeper(store: lockedStart)
    handEdit(lockedStart, "not a record")
    lockedStartKeeper.reload()
    lock(lockedStart)
    let lockedOutcome = lockedStartKeeper.startNewRecord()
    let lockedNames = (try? fm.contentsOfDirectory(atPath: lockedStart.directory.path)) ?? []
    unlock(lockedStart)
    expect(lockedOutcome != nil && bytes(lockedStart) == junk && !lockedNames.contains { $0.hasPrefix("answering.unreadable") } && lockedStartKeeper.problem != nil && lockedStartKeeper.answering.isEmpty,
           "Start a new record in a folder that cannot be written changes nothing, and says so")
    let mendedFirst = store(record: record([a]))
    let mendedKeeper = SettingsKeeper(store: mendedFirst)
    handEdit(mendedFirst, "not a record")
    mendedKeeper.reload()
    handEdit(mendedFirst, record([a]))
    let mendedOutcome = mendedKeeper.startNewRecord()
    let mendedNames = (try? fm.contentsOfDirectory(atPath: mendedFirst.directory.path)) ?? []
    expect(mendedOutcome == nil && mendedKeeper.answers(home: a) && !mendedNames.contains { $0.hasPrefix("answering.unreadable") },
           "A record that reads again by the time Start a new record is pressed is taken as it is, and nothing is moved")

    // MARK: Writes that fail

    let stuck = store(record: record([a]))
    let stuckKeeper = SettingsKeeper(store: stuck)
    lock(stuck)
    let stuckOutcome = stuckKeeper.stopAnswering(home: a)
    stuckKeeper.reload()
    stuckKeeper.flush()
    let stuckLost = stuckKeeper.unsavedChanges
    let stuckProblem = stuckKeeper.problem
    unlock(stuck)
    let stuckRestart = SettingsKeeper(store: stuck)
    expect(stuckOutcome != nil && !stuckKeeper.answers(home: a) && stuckProblem?.hasPrefix("Your last change was not saved.") == true
           && stuckLost == ["Answering permission prompts for \(a): stopped, but after a restart it could answer again"] && stuckRestart.answers(home: a),
           "Stop answering with the record unwritable: off at once and through a reload, named for the quit question, and a restart with the file unchanged would answer again, as the line says")
    stuckKeeper.flush()
    expect(stuckKeeper.unsavedChanges.isEmpty && stuckKeeper.problem == nil && !SettingsKeeper(store: stuck).answers(home: a),
           "Once the folder can be written again, the retry at quit writes the stop, and nothing is left to ask about")

    let flipping = store(record: record([a]))
    let flipKeeper = SettingsKeeper(store: flipping)
    lock(flipping)
    flipKeeper.stopAnswering(home: a)
    let flipOn = turnOnAnswering(flipKeeper, home: c, ticket: flipKeeper.stops.ticket)
    let flipLost = flipKeeper.unsavedChanges
    let flipBack = turnOnAnswering(flipKeeper, home: a, ticket: flipKeeper.stops.ticket)
    let flipAfter = flipKeeper.unsavedChanges
    unlock(flipping)
    expect(flipOn != nil && !flipKeeper.answers(home: c) && flipLost == ["Answering permission prompts for \(a): stopped, but after a restart it could answer again"],
           "Turn on that cannot be written is not done, and a stop before it that could not be written still holds and is still named")
    expect(flipBack == nil && flipKeeper.answers(home: a) && flipAfter.isEmpty,
           "Turn on for a login the record still lists needs no write: it is done, and the stop it replaces is no longer waiting")

    let pinned = store(record: record([a, b, c]))
    let pinnedKeeper = SettingsKeeper(store: pinned)
    lock(pinned)
    pinnedKeeper.stopAnswering(home: b)
    pinnedKeeper.stopAnswering(home: c)
    handEdit(pinned, record([a, c]))
    pinnedKeeper.stopAnswering(home: a)
    handEdit(pinned, record([a, b, c]))
    pinnedKeeper.reload()
    let pinnedAnswers = [a, b, c].map { pinnedKeeper.answers(home: $0) }
    unlock(pinned)
    expect(pinnedAnswers == [false, true, false],
           "A stop the record already holds is done at any read of it, a failed write's included, so putting that login back by hand stands, and stops still not written keep waiting")

    let ending = store(settings: #"{"apps":{"endLingeringProcesses":true}}"#)
    let endingKeeper = SettingsKeeper(store: ending)
    let endingWasOn = endingKeeper.settings.apps.endLingeringProcesses
    try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: ending.answeringURL.path)
    lock(ending)
    var endingOff = endingKeeper.settings
    endingOff.apps.endLingeringProcesses = false
    endingKeeper.edit(endingOff)
    endingKeeper.save()
    endingKeeper.flush()
    let endingLost = endingKeeper.unsavedChanges
    unlock(ending)
    try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ending.answeringURL.path)
    let endingRestart = SettingsKeeper(store: ending)
    expect(endingWasOn && !endingKeeper.settings.apps.endLingeringProcesses && endingLost.contains("End Claude processes left behind by an editor: off") && endingRestart.endsLingeringProcesses,
           "Automatic ending turned off with both files unwritable and the record unreadable is named as not saved: a restart once they read again has it on")
    let garbled = store(settings: #"{"apps":{"endLingeringProcesses":true}}"#)
    let garbledKeeper = SettingsKeeper(store: garbled)
    handEdit(garbled, "not a record")
    garbledKeeper.reload()
    try? Data("{ \"apps\": ".utf8).write(to: garbled.settingsURL)
    var garbledOff = garbledKeeper.settings
    garbledOff.apps.endLingeringProcesses = false
    garbledKeeper.edit(garbledOff)
    garbledKeeper.flush()
    expect(!garbledKeeper.settings.apps.endLingeringProcesses && garbledKeeper.unsavedChanges.contains("End Claude processes left behind by an editor: off"),
           "The same with the record garbled and settings.json half edited: an off assumed because the record cannot be read is never counted as saved")

    // An unreadable record holds automatic ending off where it is used, and changes
    // nothing the owner set.
    let held = store(settings: #"{"apps":{"endLingeringProcesses":true}}"#, record: record([a]))
    handEdit(held, "not a record")
    let heldKeeper = SettingsKeeper(store: held)
    var heldEdit = heldKeeper.settings
    heldEdit.extras.keepAwake.toggle()
    heldKeeper.edit(heldEdit)
    let heldSaved = heldKeeper.save()
    heldKeeper.flush()
    let heldQuit = heldKeeper.unsavedChanges
    let heldRuns = heldKeeper.endsLingeringProcesses
    expect(heldSaved && endingInFile(held) == true && heldKeeper.settings.apps.endLingeringProcesses && !heldRuns && heldQuit.isEmpty,
           "With the record unreadable, a save for another change leaves automatic ending on in settings.json as the owner set it, it does not run, and the quit question names nothing")
    handEdit(held, record([a]))
    heldKeeper.reload()
    expect(heldKeeper.endsLingeringProcesses && heldKeeper.answers(home: a) && endingInFile(held) == true,
           "Once the record reads again, automatic ending runs as its setting says, with nothing written in between")
    handEdit(held, "{}")
    heldKeeper.reload()
    heldKeeper.save()
    let heldLater = heldKeeper.endsLingeringProcesses
    heldKeeper.flush()
    expect(!heldLater && endingInFile(held) == true && heldKeeper.unsavedChanges.isEmpty,
           "A record that becomes unreadable while running stops automatic ending without touching settings.json or the quit question")

    let untouched = store(settings: #"{"apps":{"endLingeringProcesses":true}}"#, record: record([a]))
    handEdit(untouched, "not a record")
    lock(untouched)
    let untouchedKeeper = SettingsKeeper(store: untouched)
    untouchedKeeper.flush()
    let untouchedQuit = untouchedKeeper.unsavedChanges
    unlock(untouched)
    expect(untouchedQuit.isEmpty && endingInFile(untouched) == true,
           "With the record unreadable and nothing writable, the quit question is empty when the owner changed nothing")

    let waitingOn = store(settings: #"{"apps":{"endLingeringProcesses":false}}"#, record: record([], endingOff: true))
    let waitingKeeper = SettingsKeeper(store: waitingOn)
    let offBefore = waitingOn.readAnsweringRecord()
    handEdit(waitingOn, "not a record")
    waitingKeeper.reload()
    var waitingEdit = waitingKeeper.settings
    waitingEdit.apps.endLingeringProcesses = true
    waitingKeeper.edit(waitingEdit)
    waitingKeeper.save()
    let waitingRuns = waitingKeeper.endsLingeringProcesses
    let waitingQuit = waitingKeeper.unsavedChanges
    let waitingProblem = waitingKeeper.problem
    let waitingKept = waitingKeeper.settings.apps.endLingeringProcesses && endingInFile(waitingOn) == true
    if let offBefore { handEdit(waitingOn, offBefore) }
    waitingKeeper.reload()
    waitingKeeper.flush()
    expect(!waitingRuns && waitingKept && waitingKeeper.problem == nil && waitingProblem?.contains("automatic ending does not run") == true
           && waitingProblem?.hasPrefix("Your last change was not saved.") == false && waitingQuit.isEmpty
           && !waitingKeeper.endsLingeringProcesses && !waitingKeeper.settings.apps.endLingeringProcesses && waitingOn.readAnsweringRecord()?.endingOff == true
           && endingInFile(waitingOn) == false && waitingKeeper.unsavedChanges.isEmpty && !SettingsKeeper(store: waitingOn).endsLingeringProcesses,
           "Turned on in Settings while the record cannot be read: the setting is kept as flipped, Settings says it is held off, nothing waits for the record, and once the record reads saying off it decides: off, not written over, and nothing to name")

    // MARK: Held prompts

    let cards = store(record: record([a, b]))
    let cardKeeper = SettingsKeeper(store: cards)
    let broker = ApprovalBroker()
    let replyA = RecordingReply(), replyB = RecordingReply()
    // Held as the app holds them: each with the grant it was held under.
    if let fromA = request(from: a, id: "card-a"), let fromB = request(from: b, id: "card-b") {
        let grantA = ApprovalGate.grant(for: fromA, answering: cardKeeper.answeringNow, front: .elsewhere)
        let grantB = ApprovalGate.grant(for: fromB, answering: cardKeeper.answeringNow, front: .elsewhere)
        _ = blocking {
            let first = await broker.hold(fromA, reply: replyA, grant: grantA)
            let second = await broker.hold(fromB, reply: replyB, grant: grantB)
            return first && second
        }
    }
    let unchanged = cardKeeper.answering
    blocking { await broker.release(keeping: unchanged) }
    let heldWhileListed = replyA.decisions.isEmpty && replyB.decisions.isEmpty
    handEdit(cards, record([b]))
    cardKeeper.reload()
    let dropped = cardKeeper.answering
    blocking { await broker.release(keeping: dropped) }
    expect(heldWhileListed && replyA.decisions.first?.0 == Bridge.Decision.none && replyB.decisions.isEmpty,
           "A held prompt is let go with no decision when the record changes on disk to drop its login, and another login's stays")
    handEdit(cards, "{}")
    cardKeeper.reload()
    let unreadableNow = cardKeeper.answering
    let left = blocking { () -> Int in
        await broker.release(keeping: unreadableNow)
        return await broker.requests.count
    }
    expect(replyB.decisions.first?.0 == Bridge.Decision.none && left == 0, "Every held prompt is let go once the record can no longer be read")

    // MARK: Reset

    let resetting = store(settings: #"{"apps":{"endLingeringProcesses":false}}"#, record: record([a]))
    let resetKeeper = SettingsKeeper(store: resetting)
    handEdit(resetting, record([a, b]))
    resetKeeper.reset()
    expect(resetting.readAnsweringRecord() == AnsweringRecord(answering: [], endingOff: true) && resetKeeper.answering.isEmpty && !SettingsKeeper(store: resetting).answers(home: b),
           "Reset all settings takes every login out of the record, one added on disk since included, and records automatic ending off even when it was off already")

    runRecordEdgeChecks(root: root, logins: (a, b), store: store, record: record)

    runFolderAndWaitingChecks(root: root, store: store)

    runHeldGrantAndUnsavedOnChecks(root: root, store: store)

    runAnsweringSequenceChecks(logins: [a, b, c], root: root.appendingPathComponent("sequences"))
}

/// A grant is for one folder on disk; nothing waiting turns anything on or is looked up
/// on disk again; no writer writes what its reader refuses; and what the app says
/// after a change it made only in part.
@MainActor private func runFolderAndWaitingChecks(root: URL, store: (String?, AnsweringRecord?) -> SettingsStore) {
    let fm = FileManager.default
    let base = root.appendingPathComponent("folders")
    func path(_ name: String) -> String { base.appendingPathComponent(name).path }
    func lock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path) }
    func unlock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path) }
    func bytes(_ url: URL) -> Data? { fm.contents(atPath: url.path) }
    func request(from home: String, id: String) -> ApprovalRequest? {
        let line = #"{"v":1,"kind":"hook","home":"\#(home)","sentAt":1,"reply":true,"id":"\#(id)","fields":{"session_id":"s"},"request":{"kind":"permission","tool":"Bash","input":{"command":"ls"},"folder":"/w","complete":true}}"#
        return BridgeRequest.decode(Data(line.utf8)).map { ApprovalRequest($0, receivedAt: .now) }
    }
    func held(_ keeper: SettingsKeeper, from home: String) -> Bool {
        request(from: home, id: "h").map { ApprovalGate.shouldHold($0, answering: keeper.answeringNow, front: .elsewhere) } ?? false
    }
    func clickSent(_ keeper: SettingsKeeper, from home: String) -> Bool {
        guard let request = request(from: home, id: "c") else { return true }
        let broker = ApprovalBroker(), reply = RecordingReply()
        let grant = ApprovalGate.grant(for: request, answering: keeper.answeringNow, front: .elsewhere)
        let answering = keeper.answeringNow
        return blocking {
            _ = await broker.hold(request, reply: reply, grant: grant)
            return await broker.answer(.allowOnce, id: request.id, home: request.home, sessionID: request.sessionID, answering: answering)
        } || reply.decisions.contains { $0.0 == .allow }
    }
    func move(_ from: String, _ to: String) { try? fm.moveItem(atPath: from, toPath: to) }
    func installAnswering(_ home: String) {
        if let plan = try? ClaudeIntegration.installPlan(.answering, home: URL(fileURLWithPath: home), bridge: answeringHelper, version: ClaudeIntegration.Version(2, 1, 284)) {
            _ = try? ClaudeIntegration.apply(plan)
        }
    }
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)

    // MARK: A grant is for one folder on disk

    let profile = path("claude")
    try? fm.createDirectory(atPath: profile, withIntermediateDirectories: true)
    let swapStore = store(nil, AnsweringRecord())
    let swapKeeper = SettingsKeeper(store: swapStore)
    let confirmed = turnOnAnswering(swapKeeper, home: profile, ticket: swapKeeper.stops.ticket) == nil && swapKeeper.answers(home: profile)
    let grantBytes = bytes(swapStore.answeringURL)
    move(profile, path("claude-a"))
    try? fm.createDirectory(atPath: profile, withIntermediateDirectories: true)
    installAnswering(profile)
    swapKeeper.reload()
    let swapped = (answers: swapKeeper.answers(home: profile), held: held(swapKeeper, from: profile), click: clickSent(swapKeeper, from: profile))
    let swapRelaunch = SettingsKeeper(store: swapStore)
    let unmatched = AnsweringRecord.unmatched(swapKeeper.answering, homes: [profile]).map(\.folder)
    expect(confirmed && ClaudeIntegration.installed(home: URL(fileURLWithPath: profile)).answering && !swapped.answers && !swapped.held && !swapped.click
           && !swapRelaunch.answers(home: profile) && !held(swapRelaunch, from: profile) && !clickSent(swapRelaunch, from: profile) && bytes(swapStore.answeringURL) == grantBytes,
           "Answering confirmed for folder A, A moved aside and another profile with the answering entry put at its path, the record untouched: not held, a click allows nothing, also after a relaunch")
    expect(unmatched == [Bridge.loginFolder(profile)] && !swapKeeper.answering.isEmpty,
           "Settings lists the entry for the folder moved aside among those that match no login, so it can be taken out")
    move(profile, path("claude-b"))
    move(path("claude-a"), profile)
    expect(swapKeeper.answers(home: profile) && held(swapKeeper, from: profile) && SettingsKeeper(store: swapStore).answers(home: profile),
           "Folder A put back at its path, the same folder on disk, is answered again, also after a relaunch")
    move(profile, path("claude-a"))
    move(path("claude-b"), profile)
    let newPlan = try? ClaudeIntegration.installPlan(.answering, login: .init(home: profile), bridge: answeringHelper, version: ClaudeIntegration.Version(2, 1, 284))
    let newOutcome = newPlan.flatMap { plan in (try? ClaudeIntegration.apply(plan)).map { swapKeeper.finished($0, ticket: swapKeeper.stops.ticket) } }
    let newIdentity = Bridge.folderIdentity(profile) ?? []
    let newEntries = swapStore.readAnsweringRecord()?.answering ?? []
    expect(newPlan?.needsConfirmation == true && newPlan?.preview.contains(Bridge.loginFolder(profile)) == true && newOutcome == .some(nil)
           && newEntries.count == 1 && newEntries.first.map { [$0.device, $0.inode] } == newIdentity && swapKeeper.answers(home: profile)
           && AnsweringRecord.unmatched(swapKeeper.answering, homes: [profile]).isEmpty,
           "Turn on for the new folder at that path, with the sheet, replaces the entry with one for that folder, and it is answered")
    let goneStore = store(nil, AnsweringRecord())
    let goneKeeper = SettingsKeeper(store: goneStore)
    let gone = path("gone")
    try? fm.createDirectory(atPath: gone, withIntermediateDirectories: true)
    let goneOn = turnOnAnswering(goneKeeper, home: gone, ticket: goneKeeper.stops.ticket) == nil
    try? fm.removeItem(atPath: gone)
    let goneEntry = AnsweringRecord.unmatched(goneKeeper.answering, homes: []).first?.folder ?? ""
    let goneStop = goneKeeper.stopAnswering(home: goneEntry)
    expect(goneOn && goneStop == nil && goneStore.readAnsweringRecord()?.answering.isEmpty == true,
           "Stop answering for an entry whose folder is gone takes it out")
    let dotted = path("dotted"), elsewhere = path("elsewhere/inner")
    for folder in [dotted, elsewhere] { try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true) }
    try? fm.createSymbolicLink(atPath: "\(dotted)/sub", withDestinationPath: elsewhere)
    let dottedIdentity = Bridge.folderIdentity(dotted) ?? [0, 0]
    let dottedEntry = AnsweringRecord.Entry(folder: "\(Bridge.loginFolder(dotted))/sub/..", device: dottedIdentity[0], inode: dottedIdentity[1])
    let plainEntry = AnsweringRecord.Entry(folder: Bridge.loginFolder(dotted), device: dottedIdentity[0], inode: dottedIdentity[1])
    expect(!AnsweringRecord.lists([dottedEntry], home: dotted) && AnsweringRecord.lists([plainEntry], home: dotted),
           "An entry whose path reads as the login's folder but leads elsewhere on disk, through a link and .., does not list it, even with its device and file number")

    // MARK: Nothing waiting turns automatic ending on

    // The review's steps: off in settings.json and a record that permits it; turned on
    // while settings.json cannot be saved; an off put in the record and read; the record
    // moved aside and settings.json changed outside, still saying off; read again.
    let ending = store(#"{"apps":{"endLingeringProcesses":false}}"#, AnsweringRecord())
    let endingKeeper = SettingsKeeper(store: ending)
    lock(ending)
    var endingOn = endingKeeper.settings
    endingOn.apps.endLingeringProcesses = true
    endingKeeper.edit(endingOn)
    let endingTaken = endingKeeper.settings.apps.endLingeringProcesses || endingKeeper.notice?.hasPrefix("Automatic ending could not be turned on") != true
    try? AnsweringRecord(endingOff: true).encoded().write(to: ending.answeringURL)
    endingKeeper.reload()
    let endingShownOff = !endingKeeper.settings.apps.endLingeringProcesses
    unlock(ending)
    move(ending.answeringURL.path, ending.directory.appendingPathComponent("answering-aside.json").path)
    try? Data(#"{"apps":{"endLingeringProcesses":false},"notices":{"sound":true}}"#.utf8).write(to: ending.settingsURL)
    endingKeeper.reload()
    endingKeeper.save()
    endingKeeper.flush()
    expect(!endingTaken && endingShownOff && !endingKeeper.settings.apps.endLingeringProcesses && !endingKeeper.endsLingeringProcesses && endingKeeper.settings.notices.sound
           && ending.read().settings?.apps.endLingeringProcesses == false && !SettingsKeeper(store: ending).endsLingeringProcesses,
           "Automatic ending turned on while settings.json cannot be saved: refused at once with the reason, and after an off in the record read, the record moved aside and settings.json changed outside saying off, then read again: off in settings.json, in Settings and after a restart, and it does not run")
    let healthy = store(#"{"apps":{"endLingeringProcesses":false}}"#, AnsweringRecord())
    let healthyKeeper = SettingsKeeper(store: healthy)
    var healthyOn = healthyKeeper.settings
    healthyOn.apps.endLingeringProcesses = true
    healthyKeeper.edit(healthyOn)
    expect(healthyKeeper.save() && healthy.read().settings?.apps.endLingeringProcesses == true && healthyKeeper.endsLingeringProcesses,
           "Automatic ending turned on with both files healthy is saved and runs")
    let outsideOn = store(#"{"apps":{"endLingeringProcesses":false}}"#, AnsweringRecord())
    let outsideKeeper = SettingsKeeper(store: outsideOn)
    lock(outsideOn)
    outsideKeeper.edit(endingOn)
    let outsideRefused = !outsideKeeper.settings.apps.endLingeringProcesses
    outsideKeeper.save()
    unlock(outsideOn)
    try? Data(#"{"apps":{"endLingeringProcesses":false},"notch":{"width":90}}"#.utf8).write(to: outsideOn.settingsURL)
    outsideKeeper.reload()
    outsideKeeper.save()
    expect(outsideRefused && !outsideKeeper.settings.apps.endLingeringProcesses && outsideOn.read().settings?.apps.endLingeringProcesses == false && !outsideKeeper.endsLingeringProcesses
           && outsideKeeper.notice?.hasPrefix("Automatic ending could not be turned on") == true,
           "Automatic ending turned on while settings.json cannot be saved is refused at once, and after settings.json changed outside still saying off nothing turns it on later")

    // The same for a login added to a list: a Turn on that cannot be saved is refused,
    // and nothing of it is put over a changed file later.
    let listed = path("listed")
    try? fm.createDirectory(atPath: listed, withIntermediateDirectories: true)
    let listStore = store("{}", AnsweringRecord())
    let listKeeper = SettingsKeeper(store: listStore)
    lock(listStore)
    let listRefusal = listKeeper.finished(.hooks, .turnOn, login: .init(home: listed), ticket: listKeeper.stops.ticket)
    let listShown = listKeeper.settings.integrations.isOn(.hooks, home: listed)
    listKeeper.save()
    unlock(listStore)
    try? Data(#"{"notices":{"sound":true}}"#.utf8).write(to: listStore.settingsURL)
    listKeeper.reload()
    listKeeper.save()
    expect(!listShown && listRefusal?.hasPrefix("Claude events for \(Bridge.loginFolder(listed)) could not be turned on") == true
           && !listKeeper.settings.integrations.isOn(.hooks, home: listed) && listStore.read().settings?.integrations.claudeHooks.isEmpty == true,
           "Lifecycle events turned on for a login while settings.json cannot be saved: refused at once with the reason, and after settings.json changed outside the login is not put in the list")

    // An off flipped back on before any save leaves no off waiting.
    let flipBack = store(#"{"extras":{"keepAwake":true}}"#, AnsweringRecord())
    let flipBackKeeper = SettingsKeeper(store: flipBack)
    lock(flipBack)
    var awakeOff = flipBackKeeper.settings
    awakeOff.extras.keepAwake = false
    flipBackKeeper.edit(awakeOff)
    flipBackKeeper.save()
    var awakeOn = flipBackKeeper.settings
    awakeOn.extras.keepAwake = true
    flipBackKeeper.edit(awakeOn)
    unlock(flipBack)
    try? Data(#"{"extras":{"keepAwake":true},"notices":{"sound":true}}"#.utf8).write(to: flipBack.settingsURL)
    flipBackKeeper.reload()
    flipBackKeeper.save()
    expect(flipBackKeeper.settings.extras.keepAwake && flipBack.read().settings?.extras.keepAwake == true && flipBackKeeper.settings.notices.sound,
           "A switch turned off and back on while settings.json cannot be saved, then an outside edit: the off is not put back")

    // MARK: A waiting login switch stays with the folder it was made for

    for (part, key) in [(ClaudeIntegration.Part.hooks, "claudeHooks"), (.statusLine, "claudeStatusLine")] {
        let folderA = path("\(key)-A"), folderB = path("\(key)-B"), link = path("\(key)-L")
        for folder in [folderA, folderB] { try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: folderA)
        let realA = Bridge.loginFolder(folderA), realB = Bridge.loginFolder(folderB)
        let both = #"{"integrations":{"\#(key)":["\#(realA)","\#(realB)"]}}"#
        let waiting = store(both, AnsweringRecord())
        let waitingKeeper = SettingsKeeper(store: waiting)
        lock(waiting)
        waitingKeeper.finished(part, .turnOff, login: .init(home: link), ticket: waitingKeeper.stops.ticket)
        let waitingSaved = waitingKeeper.save()
        try? fm.removeItem(atPath: link)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: folderB)
        try? Data(#"{"integrations":{"\#(key)":["\#(realA)","\#(realB)"]},"notices":{"sound":true}}"#.utf8).write(to: waiting.settingsURL)
        unlock(waiting)
        waitingKeeper.reload()
        let inMemory = waitingKeeper.settings.integrations.logins(part)
        waitingKeeper.save()
        let inFile = waiting.read().settings?.integrations.logins(part)
        let name = part == .hooks ? "events" : "status line"
        expect(!waitingSaved && inMemory == [realB] && inFile == [realB] && waitingKeeper.settings.notices.sound,
               "A and B with the \(name) on, Turn off of A through a link while settings.json cannot be saved, the link pointed at B, an outside edit, access back, read again: A is out and B still in, in Settings and in the file")

        // A in the list only as the link's spelling: Turn off takes that entry out at
        // once, and the retry takes out that spelling, never B's own entry.
        try? fm.removeItem(atPath: link)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: folderA)
        let spelled = store(#"{"integrations":{"\#(key)":["\#(link)","\#(realB)"]}}"#, AnsweringRecord())
        let spelledKeeper = SettingsKeeper(store: spelled)
        lock(spelled)
        spelledKeeper.finished(part, .turnOff, login: .init(home: folderA), ticket: spelledKeeper.stops.ticket)
        let offAtOnce = !spelledKeeper.settings.integrations.logins(part).contains { Bridge.namesLogin($0, folderA) }
        spelledKeeper.save()
        try? fm.removeItem(atPath: link)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: folderB)
        try? Data(#"{"integrations":{"\#(key)":["\#(link)","\#(realB)"]},"notices":{"sound":true}}"#.utf8).write(to: spelled.settingsURL)
        unlock(spelled)
        spelledKeeper.reload()
        let spelledInMemory = spelledKeeper.settings.integrations.logins(part)
        spelledKeeper.save()
        expect(offAtOnce && spelledInMemory == [realB] && spelled.read().settings?.integrations.logins(part) == [realB],
               "A in the \(name) list only as a link's path: Turn off of A while settings.json cannot be saved takes that entry out at once, and after the link is pointed at B and the file read again, B's own entry is still in")

        // Two waiting offs whose lists shared the link's spelling: the second does not
        // take the place of the first.
        try? fm.removeItem(atPath: link)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: folderA)
        let three = #""\#(realA)","\#(realB)","\#(link)""#
        let shared = store(#"{"integrations":{"\#(key)":[\#(three)]}}"#, AnsweringRecord())
        let sharedKeeper = SettingsKeeper(store: shared)
        lock(shared)
        sharedKeeper.finished(part, .turnOff, login: .init(home: folderA), ticket: sharedKeeper.stops.ticket)
        sharedKeeper.save()
        try? fm.removeItem(atPath: link)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: folderB)
        sharedKeeper.finished(part, .turnOff, login: .init(home: folderB), ticket: sharedKeeper.stops.ticket)
        sharedKeeper.save()
        try? Data(#"{"integrations":{"\#(key)":[\#(three)]},"notices":{"sound":true}}"#.utf8).write(to: shared.settingsURL)
        unlock(shared)
        sharedKeeper.reload()
        let sharedInMemory = sharedKeeper.settings.integrations.logins(part)
        sharedKeeper.save()
        expect(sharedInMemory.isEmpty && shared.read().settings?.integrations.logins(part).isEmpty == true && sharedKeeper.settings.notices.sound,
               "Turn off of A, then the link that named A pointed at B and Turn off of B, both while settings.json cannot be saved, then an outside edit: both offs are put back, A is not left on in the \(name) list")

        // A's folder made into a link to B's while A's off waits: a switch for B is
        // still another switch, as the folders differ to the letter.
        let folderX = path("\(key)-X")
        try? fm.createDirectory(atPath: folderX, withIntermediateDirectories: true)
        let realX = Bridge.loginFolder(folderX)
        let relinked = store(#"{"integrations":{"\#(key)":["\#(realX)","\#(realB)"]}}"#, AnsweringRecord())
        let relinkedKeeper = SettingsKeeper(store: relinked)
        lock(relinked)
        relinkedKeeper.finished(part, .turnOff, login: .init(home: folderX), ticket: relinkedKeeper.stops.ticket)
        relinkedKeeper.save()
        move(folderX, path("\(key)-X-aside"))
        try? fm.createSymbolicLink(atPath: folderX, withDestinationPath: folderB)
        relinkedKeeper.finished(part, .turnOn, login: .init(home: folderB), ticket: relinkedKeeper.stops.ticket)
        relinkedKeeper.save()
        try? Data(#"{"integrations":{"\#(key)":["\#(realX)","\#(realB)"]},"notices":{"sound":true}}"#.utf8).write(to: relinked.settingsURL)
        unlock(relinked)
        relinkedKeeper.reload()
        let relinkedInMemory = relinkedKeeper.settings.integrations.logins(part)
        relinkedKeeper.save()
        expect(relinkedInMemory == [realB] && relinked.read().settings?.integrations.logins(part) == [realB],
               "Turn off of A while settings.json cannot be saved, then A's folder made into a link to B's and Turn on of B, then an outside edit: A's off is still put back, by its path to the letter")
    }

    // MARK: No writer writes what its reader refuses

    let windows = (0..<(SettingsStore.largestFile - 5_000) / 1_012).map { #""\#(String(repeating: "m", count: 1_000))\#($0)":1"# }
    let compact = #"{"models":{"contextWindows":{\#(windows.joined(separator: ","))}}}"#
    let growing = store(compact, AnsweringRecord())
    let growingBytes = bytes(growing.settingsURL)
    let growingKeeper = SettingsKeeper(store: growing)
    var louder = growingKeeper.settings
    louder.notices.sound = true
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let grownSize = (try? encoder.encode(louder))?.count ?? 0
    let readsAtFirst = (growingBytes?.count ?? .max) <= SettingsStore.largestFile && growing.read().settings?.models.contextWindows.count == windows.count
    growingKeeper.edit(louder)
    let growingSaved = growingKeeper.save()
    let growingProblem = growingKeeper.problem ?? ""
    var awake = growingKeeper.settings
    awake.extras.keepAwake = true
    growingKeeper.edit(awake)
    let awakeRefused = !growingKeeper.settings.extras.keepAwake && growingKeeper.notice?.hasPrefix("Keep-awake could not be turned on: with this change settings.json would be larger than 4 MB") == true
    growingKeeper.flush()
    expect(readsAtFirst && grownSize > SettingsStore.largestFile && !growingSaved && bytes(growing.settingsURL) == growingBytes && growingKeeper.needsSave
           && growingProblem.hasPrefix("Your last change was not saved.") && growingProblem.contains("larger than 4 MB")
           && growingKeeper.unsavedChanges == ["Other changes made in Settings"] && SettingsKeeper(store: growing).settings.models.contextWindows.count == windows.count,
           "A settings.json just under 4 MB that a save would push over it: refused, the file byte for byte as it was, the change still waiting, Settings naming the limit, and the change named at quit")
    expect(awakeRefused && bytes(growing.settingsURL) == growingBytes && !growingKeeper.unsavedChanges.contains { $0.hasPrefix("Keep the Mac awake") },
           "Keep-awake turned on where the write would push settings.json over 4 MB: refused at once, off, Settings naming the limit, the file as it was, and nothing named at quit")
    let bigRecord = store(nil, AnsweringRecord())
    var huge = AnsweringRecord()
    for number in 0..<(SettingsStore.largestFile / 60) { huge.insertPath("/\(String(repeating: "r", count: 40))/\(number)") }
    let hugeRecordRefused = (try? bigRecord.writeAnsweringRecord(huge, over: bigRecord.readAnsweringRecordRevision().revision)) == nil
    expect(hugeRecordRefused && bigRecord.readAnsweringRecord() == AnsweringRecord(),
           "An answering record that would be larger than 4 MB is not written, and the one there is left as it was")
    let badRecordBefore = bytes(bigRecord.answeringURL)
    var notReadBack = false
    do {
        try bigRecord.writeAnsweringRecord(AnsweringRecord(answering: [AnsweringRecord.Entry(folder: "relative", device: 1, inode: 2)]),
                                           over: bigRecord.readAnsweringRecordRevision().revision)
    } catch SettingsStore.SaveError.wouldNotReadBack {
        notReadBack = true
    } catch {}
    expect(notReadBack && bytes(bigRecord.answeringURL) == badRecordBefore,
           "An answering record the reader would refuse, such as one with a path that is not a full path, is not written")
    let boundFile = root.appendingPathComponent("bound.json")
    try? Data(count: SettingsStore.largestFile).write(to: boundFile)
    let atBound = SettingsStore.contents(of: boundFile) != nil
    try? Data(count: SettingsStore.largestFile + 1).write(to: boundFile)
    expect(atBound && SettingsStore.contents(of: boundFile) == nil
           && SettingsStore.fits(Data(count: SettingsStore.largestFile)) && !SettingsStore.fits(Data(count: SettingsStore.largestFile + 1)),
           "The writers' size check and the reader agree to the byte: 4 MB is read and written, one byte more is neither")

    // The "cannot be read" messages name the limit when size is the reason, and only then.
    let oversized = store(nil, nil)
    let padding = String(repeating: " ", count: SettingsStore.largestFile)
    try? Data((#"{"notices":{"sound":true}}"# + padding).utf8).write(to: oversized.settingsURL)
    try? (((try? AnsweringRecord().encoded()) ?? Data()) + Data(padding.utf8)).write(to: oversized.answeringURL)
    let oversizedKeeper = SettingsKeeper(store: oversized)
    let oversizedProblem = oversizedKeeper.problem ?? ""
    let oversizedBytes = bytes(oversized.settingsURL)
    oversizedKeeper.save()
    let afterSave = oversizedKeeper.problem ?? ""
    expect(afterSave.contains("settings.json is larger than 4 MB") && bytes(oversized.settingsURL) == oversizedBytes,
           "A save with nothing to write while settings.json is larger than 4 MB leaves it as it is and Settings still says why it cannot be read")
    let halfEdited = store(#"{ "notices": "#, nil)
    try? Data("{".utf8).write(to: halfEdited.answeringURL)
    let halfProblem = SettingsKeeper(store: halfEdited).problem ?? ""
    expect(oversizedProblem.contains("settings.json is larger than 4 MB") && oversizedProblem.contains("(answering.json) is larger than 4 MB")
           && !halfProblem.contains("larger than") && halfProblem.contains("cannot be read"),
           "Settings says settings.json or answering.json cannot be read because it is larger than 4 MB when that is why, and not for a file that is only half written")

    // The override files are read with the same bound.
    let overrides = store(nil, nil)
    let app = KnownApps.defaults.prefix(1).map { $0 }
    let appBytes = (try? JSONEncoder().encode(app)) ?? Data()
    try? Data(#"{"opus-9": 123}"#.utf8).write(to: overrides.modelWindowsURL)
    try? appBytes.write(to: overrides.knownAppsURL)
    let smallRead = overrides.fileModelContextWindows() == ["opus-9": 123] && overrides.fileKnownApps() == app
    try? Data((#"{"opus-9": 123}"# + padding).utf8).write(to: overrides.modelWindowsURL)
    try? (appBytes + Data(padding.utf8)).write(to: overrides.knownAppsURL)
    expect(smallRead && overrides.fileModelContextWindows().isEmpty && overrides.fileKnownApps().isEmpty,
           "model-context-windows.json and known-apps.json larger than 4 MB are not read, and smaller ones are")

    // MARK: What a change made only in part says

    let partial = path("partial")
    try? fm.createDirectory(atPath: partial, withIntermediateDirectories: true)
    let version = ClaudeIntegration.Version(2, 1, 284)
    let stopStore = store(nil, AnsweringRecord())
    let stopKeeper = SettingsKeeper(store: stopStore)
    let early = stopKeeper.stops.ticket
    let stopApplied = (try? ClaudeIntegration.installPlan(.answering, login: .init(home: partial), bridge: answeringHelper, version: version)).flatMap { try? ClaudeIntegration.apply($0) }
    stopKeeper.stopAnswering(home: path("other"))
    let stopOutcome = stopApplied.map { stopKeeper.finished($0, ticket: early) } ?? nil
    let entryLine = "The answering entry was written to settings.json in \(Bridge.loginFolder(partial))"
    expect(stopApplied?.wrote == true && stopOutcome?.hasPrefix(entryLine) == true && stopOutcome?.contains("does not answer for it") == true && !stopKeeper.answers(home: partial),
           "A Turn on whose entry was written while a stop came in says the entry was written to settings.json and that AgentNotch does not answer for it")
    try? fm.removeItem(at: ClaudeIntegration.settingsURL(home: URL(fileURLWithPath: partial)))
    let lockedStore = store(nil, AnsweringRecord())
    let lockedKeeper = SettingsKeeper(store: lockedStore)
    let lockedApplied = (try? ClaudeIntegration.installPlan(.answering, login: .init(home: partial), bridge: answeringHelper, version: version)).flatMap { try? ClaudeIntegration.apply($0) }
    lock(lockedStore)
    let lockedOutcome = lockedApplied.map { lockedKeeper.finished($0, ticket: lockedKeeper.stops.ticket) } ?? nil
    unlock(lockedStore)
    expect(lockedApplied?.wrote == true && lockedOutcome?.hasPrefix(entryLine) == true && lockedOutcome?.contains("does not answer for it") == true && !lockedKeeper.answers(home: partial),
           "A Turn on whose entry was written but whose record could not be written says the entry was written to settings.json and that AgentNotch does not answer for it")
    let offStore = store(nil, AnsweringRecord())
    let offKeeper = SettingsKeeper(store: offStore)
    let offOn = turnOnAnswering(offKeeper, home: partial, ticket: offKeeper.stops.ticket) == nil
    let offApplied = (try? ClaudeIntegration.uninstallPlan(.answering, login: .init(home: partial))).flatMap { try? ClaudeIntegration.apply($0) }
    lock(offStore)
    let offOutcome = offApplied.map { offKeeper.finished($0, ticket: offKeeper.stops.ticket) } ?? nil
    unlock(offStore)
    expect(offOn && offApplied?.wrote == true && offOutcome?.hasPrefix("The answering entry was taken out of settings.json in \(Bridge.loginFolder(partial)).") == true
           && offOutcome?.contains("could not write that down") == true,
           "A Turn off whose entry was taken out but whose stop could not be written says the entry was taken out of settings.json, then why the stop is not saved")
}

/// An on not saved yet goes with any change of settings.json; a held card is tied to
/// the grant it was held under; a leftover entry is taken out alone, and a stop leaves
/// another folder's entry; a refused Turn on says when an earlier grant still answers;
/// and the login lists are spelled again only where they are taken in.
@MainActor private func runHeldGrantAndUnsavedOnChecks(root: URL, store: (String?, AnsweringRecord?) -> SettingsStore) {
    let fm = FileManager.default
    let base = root.appendingPathComponent("grants")
    func path(_ name: String) -> String { base.appendingPathComponent(name).path }
    func folder(_ name: String) -> String {
        try? fm.createDirectory(atPath: path(name), withIntermediateDirectories: true)
        return path(name)
    }
    func lock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path) }
    func unlock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path) }
    func write(_ store: SettingsStore, _ text: String) { try? Data(text.utf8).write(to: store.settingsURL) }
    func text(_ store: SettingsStore) -> String? { fm.contents(atPath: store.settingsURL.path).map { String(decoding: $0, as: UTF8.self) } }
    func identity(_ entry: AnsweringRecord.Entry?) -> [UInt64]? { entry.map { [$0.device, $0.inode] } }
    func entry(_ store: SettingsStore, of home: String) -> AnsweringRecord.Entry? {
        let now = Bridge.folderIdentity(home)
        return store.readAnsweringRecord()?.answering.first { identity($0) == now }
    }
    let version = ClaudeIntegration.Version(2, 1, 284)
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)

    // MARK: Turning a switch on is saved at once, or refused

    // Every switch under the rule: the file with it explicitly off, the owner's flip to
    // on (giving what Settings says), and whether settings read it as on.
    let eventsLogin = folder("events-on"), lineLogin = folder("line-on")
    func flipOn(_ path: WritableKeyPath<AppSettings, Bool>) -> (SettingsKeeper) -> String? {
        { keeper in
            var next = keeper.settings
            next[keyPath: path] = true
            keeper.edit(next)
            return keeper.notice
        }
    }
    func listOn(_ part: ClaudeIntegration.Part, _ home: String) -> (SettingsKeeper) -> String? {
        { keeper in keeper.finished(part, .turnOn, login: .init(home: home), ticket: keeper.stops.ticket) }
    }
    let switches: [(name: String, off: String, turnOn: (SettingsKeeper) -> String?, isOn: (AppSettings) -> Bool)] = [
        ("Automatic ending", #"{"apps":{"endLingeringProcesses":false}}"#, flipOn(\.apps.endLingeringProcesses), { $0.apps.endLingeringProcesses }),
        ("Keep-awake", #"{"extras":{"keepAwake":false}}"#, flipOn(\.extras.keepAwake), { $0.extras.keepAwake }),
        ("Outage badges", #"{"extras":{"outageBadges":false}}"#, flipOn(\.extras.outageBadges), { $0.extras.outageBadges }),
        ("Claude background sessions", #"{"integrations":{"claudeBackgroundSessions":false}}"#, flipOn(\.integrations.claudeBackgroundSessions), { $0.integrations.claudeBackgroundSessions }),
        ("The Claude usage request", #"{"integrations":{"claudeUsageRequest":false}}"#, flipOn(\.integrations.claudeUsageRequest), { $0.integrations.claudeUsageRequest }),
        ("The status line for a login", #"{"integrations":{"claudeStatusLine":[]}}"#, listOn(.statusLine, lineLogin), { $0.integrations.isOn(.statusLine, home: lineLogin) }),
        ("Lifecycle events for a login", #"{"integrations":{"claudeHooks":[]}}"#, listOn(.hooks, eventsLogin), { $0.integrations.isOn(.hooks, home: eventsLogin) })
    ]
    for each in switches {
        let file = store(each.off, AnsweringRecord())
        let before = text(file), recordBefore = fm.contents(atPath: file.answeringURL.path)
        let keeper = SettingsKeeper(store: file)
        lock(file)
        let message = each.turnOn(keeper)
        let offAtOnce = !each.isOn(keeper.settings)
        keeper.flush()
        let quit = keeper.unsavedChanges
        unlock(file)
        let restart = SettingsKeeper(store: file)
        expect(offAtOnce && message?.contains("could not be turned on: settings.json could not be written") == true && quit.isEmpty && text(file) == before
               && fm.contents(atPath: file.answeringURL.path) == recordBefore && !each.isOn(restart.settings) && !restart.endsLingeringProcesses,
               "\(each.name) turned on while settings.json cannot be written: off in Settings at once, Settings says why, nothing named at quit, both files as they were, and off after a restart")
    }

    // Turned off while settings.json cannot be written: named at quit, under the label
    // Settings shows the switch with.
    let quitLabels: [(label: String, on: String, path: WritableKeyPath<AppSettings, Bool>)] = [
        ("Keep the Mac awake while a session is working", #"{"extras":{"keepAwake":true}}"#, \.extras.keepAwake),
        ("Show outages on the cards", #"{"extras":{"outageBadges":true}}"#, \.extras.outageBadges),
        ("Show Claude background sessions", #"{"integrations":{"claudeBackgroundSessions":true}}"#, \.integrations.claudeBackgroundSessions),
        ("Ask Anthropic for Claude usage", #"{"integrations":{"claudeUsageRequest":true}}"#, \.integrations.claudeUsageRequest)
    ]
    for each in quitLabels {
        let file = store(each.on, AnsweringRecord())
        let keeper = SettingsKeeper(store: file)
        lock(file)
        var next = keeper.settings
        next[keyPath: each.path] = false
        keeper.edit(next)
        keeper.flush()
        let quit = keeper.unsavedChanges
        unlock(file)
        expect(quit.contains("\(each.label): off"), "\(each.label) turned off while settings.json cannot be written is named at quit")
    }

    // The review's M1a steps: an explicit off; turned on while settings.json cannot be
    // written; an outside edit that only a scan's read sees; the original bytes and
    // access put back; quit. For every switch but automatic ending itself, ending is on
    // in both files, so the scan's getter reads settings.json, and its answer shows it
    // read the edit. Automatic ending is off in memory from the refusal on, so its getter
    // stops before any read.
    for each in switches {
        let endingRow = each.name == "Automatic ending"
        let file = store(endingRow ? each.off : #"{"apps":{"endLingeringProcesses":true},"# + each.off.dropFirst(), AnsweringRecord())
        let original = text(file)
        let keeper = SettingsKeeper(store: file)
        lock(file)
        _ = each.turnOn(keeper)
        let endingOnAtScan = keeper.settings.apps.endLingeringProcesses
        write(file, #"{"notch":{"width":90}}"#)
        let scanRuns = keeper.endsLingeringProcesses
        write(file, original ?? "")
        unlock(file)
        keeper.flush()
        let restart = SettingsKeeper(store: file)
        expect(original != nil && text(file) == original && !each.isOn(keeper.settings) && endingOnAtScan == !endingRow && !scanRuns
               && keeper.endsLingeringProcesses == !endingRow && keeper.unsavedChanges.isEmpty
               && !each.isOn(restart.settings) && restart.endsLingeringProcesses == !endingRow,
               "The review's M1a steps for \(each.name): an explicit off, turned on while settings.json cannot be written, an outside edit seen by a scan's read\(endingRow ? "" : " (made with automatic ending on, so the read is real and says off)"), the original bytes and access put back, quit: the file still says off, off after a restart, and nothing of it runs")
    }

    // The review's M1b steps: `{}`; turned on while settings.json cannot be written; the
    // explicit off written by hand; access back, read again and saved.
    for each in switches {
        let file = store("{}", AnsweringRecord())
        let keeper = SettingsKeeper(store: file)
        lock(file)
        _ = each.turnOn(keeper)
        write(file, each.off)
        unlock(file)
        keeper.reload()
        keeper.save()
        keeper.flush()
        let restart = SettingsKeeper(store: file)
        expect(text(file) == each.off && !each.isOn(keeper.settings) && !each.isOn(restart.settings) && !restart.endsLingeringProcesses,
               "The review's M1b steps for \(each.name): turned on from `{}` while settings.json cannot be written, the explicit off written by hand, access back, read again and saved: the file keeps the explicit off, and the switch is off in Settings and after a restart")
    }

    for each in switches {
        let file = store(each.off, AnsweringRecord())
        let keeper = SettingsKeeper(store: file)
        let message = each.turnOn(keeper)
        let onDisk = file.read().settings.map(each.isOn)
        expect(message == nil && onDisk == true && each.isOn(keeper.settings) && !keeper.needsSave,
               "\(each.name) turned on with healthy files: on in settings.json before the call returns")
    }

    // The installer already wrote the login's own settings.json when the app's side is
    // refused: the message says so, and names the button the row shows next, worked
    // out as the row does (`ClaudeIntegration.Installed.actions`).
    for part in [ClaudeIntegration.Part.statusLine, .hooks] {
        let home = folder("written-\(part)")
        let file = store("{}", AnsweringRecord())
        let keeper = SettingsKeeper(store: file)
        let applied = (try? ClaudeIntegration.installPlan(part, login: .init(home: home), bridge: answeringHelper, version: version)).flatMap { try? ClaudeIntegration.apply($0) }
        lock(file)
        let message = applied.map { keeper.finished($0, ticket: keeper.stops.ticket) } ?? "not applied"
        unlock(file)
        let listed = keeper.settings.integrations.isOn(part, home: home)
        let row = ClaudeIntegration.installed(home: URL(fileURLWithPath: home)).actions(for: part, answeringOn: false, needsRepair: !listed)
        expect(applied?.wrote == true && !listed && file.read().settings?.integrations.isOn(part, home: home) == false
               && message?.contains("could not be turned on: settings.json could not be written") == true
               && message?.hasSuffix("Its entry was written to settings.json in \(Bridge.loginFolder(home)), but AgentNotch does not use it until you press Repair.") == true
               && row == [.repair, .turnOff],
               "\(part == .statusLine ? "The status line" : "Lifecycle events") turned on, the login's settings.json written, then AgentNotch's settings.json cannot be written: off, and the message says the entry was written and names Repair, the button the row shows next")
    }

    // Another writer changes settings.json between the app's read and its write: once,
    // or on every try.
    for each in switches {
        for everyTry in [false, true] {
            let meanwhile = Meanwhile()
            var racing = store(each.off, AnsweringRecord())
            meanwhile.url = racing.settingsURL
            racing.beforeSettingsWrite = { meanwhile.run() }
            let keeper = SettingsKeeper(store: racing)
            meanwhile.changes = (1...(everyTry ? 5 : 1)).map { round in
                let bytes = Data(#"{"notch":{"width":\#(60 + round)}}"#.utf8)
                return { _ in bytes }
            }
            let message = each.turnOn(keeper)
            meanwhile.changes = []
            let file = racing.read().settings
            if everyTry {
                expect(meanwhile.fired == 3 && message?.contains("could not be turned on: settings.json kept changing") == true && !each.isOn(keeper.settings)
                       && file?.notch.width == 63 && file.map(each.isOn) == false,
                       "\(each.name) turned on while another writer changes settings.json between each read and write: refused, off, and the other writer's file kept as it left it")
            } else {
                expect(meanwhile.fired == 1 && message == nil && each.isOn(keeper.settings) && file?.notch.width == 61 && file.map(each.isOn) == true,
                       "\(each.name) turned on while another writer changes settings.json between the read and the write: read again and saved over that, the other writer's change kept")
            }
        }
    }

    // Automatic ending writes the record's off away first, then settings.json; any
    // failure leaves it off, with settings.json never saying on.
    func recordsWrittenMeanwhile() -> [(Data?) -> Data] {
        (1...5).map { round in
            var other = AnsweringRecord(endingOff: true)
            other.insertPath("/agentnotch-written-meanwhile-\(round)")
            let bytes = (try? other.encoded()) ?? Data()
            return { _ in bytes }
        }
    }
    let vetoMeanwhile = Meanwhile()
    var vetoStore = store(#"{"apps":{"endLingeringProcesses":false}}"#, AnsweringRecord(endingOff: true))
    vetoMeanwhile.url = vetoStore.answeringURL
    vetoStore.beforeAnsweringWrite = { vetoMeanwhile.run() }
    let vetoKeeper = SettingsKeeper(store: vetoStore)
    vetoMeanwhile.changes = recordsWrittenMeanwhile()
    _ = flipOn(\.apps.endLingeringProcesses)(vetoKeeper)
    vetoMeanwhile.changes = []
    expect(vetoMeanwhile.fired == 3 && !vetoKeeper.settings.apps.endLingeringProcesses && endingInFile(vetoStore) == false && vetoStore.readAnsweringRecord()?.endingOff == true
           && !vetoKeeper.endsLingeringProcesses && vetoKeeper.notice?.hasPrefix("Automatic ending could not be turned on: the answering record kept changing") == true
           && !SettingsKeeper(store: vetoStore).endsLingeringProcesses,
           "Automatic ending turned on while another writer changes the record on every try: refused before settings.json is written, the switch off, settings.json still off, the record still off, and it does not run")
    // Each failure point of turning automatic ending on: the record's off written away
    // first, then settings.json, then the record's off put back. `lockAt` locks the
    // folder at that write, counting both files' writes, and `unlockAt` opens it again.
    func endingFailure(lockAt: Int?, unlockAt: Int?) -> (keeper: SettingsKeeper, store: SettingsStore, settingsBytes: Data?, reason: String?) {
        var failing = store(#"{"apps":{"endLingeringProcesses":false}}"#, AnsweringRecord(endingOff: true))
        let before = try? Data(contentsOf: failing.settingsURL)
        let writes = WriteCount()
        let folder = failing.directory.path
        writes.onCall = { call in
            if call == lockAt { try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder) }
            if call == unlockAt { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        }
        failing.beforeAnsweringWrite = { writes.run() }
        failing.beforeSettingsWrite = { writes.run() }
        let keeper = SettingsKeeper(store: failing)
        if lockAt == 0 { lock(failing) }
        let reason = flipOn(\.apps.endLingeringProcesses)(keeper)
        return (keeper, failing, before, reason)
    }
    func endingStaysOff(_ run: (keeper: SettingsKeeper, store: SettingsStore, settingsBytes: Data?, reason: String?), record: Bool?) -> Bool {
        let restart = SettingsKeeper(store: run.store)
        let held = !run.keeper.settings.apps.endLingeringProcesses && endingInFile(run.store) == false
            && (try? Data(contentsOf: run.store.settingsURL)) == run.settingsBytes
            && run.store.readAnsweringRecord()?.endingOff == record
            && !run.keeper.endsLingeringProcesses && run.keeper.unsavedChanges.isEmpty
            && run.reason?.hasPrefix("Automatic ending could not be turned on: ") == true
            && !restart.settings.apps.endLingeringProcesses && !restart.endsLingeringProcesses
        unlock(run.store)
        run.keeper.flush()
        return held && endingInFile(run.store) == false && run.store.readAnsweringRecord()?.endingOff == record && !SettingsKeeper(store: run.store).endsLingeringProcesses
    }
    expect(endingStaysOff(endingFailure(lockAt: 0, unlockAt: nil), record: true),
           "Automatic ending turned on while the record's off cannot be written away: refused, the switch off, settings.json as it was, the record still off, it does not run, nothing named at quit, and off after a restart")
    expect(endingStaysOff(endingFailure(lockAt: 2, unlockAt: 3), record: true),
           "Automatic ending turned on, the record's off written away, then settings.json cannot be written: the switch off, settings.json as it was, the record's off put back, it does not run, nothing named at quit, and off after a restart")
    for recordOff in [true, false] {
        let blind = store(#"{"apps":{"endLingeringProcesses":false}}"#, AnsweringRecord(endingOff: recordOff))
        let goodRecord = try? Data(contentsOf: blind.answeringURL)
        try? Data("not a record".utf8).write(to: blind.answeringURL)
        let blindKeeper = SettingsKeeper(store: blind)
        let blindReason = flipOn(\.apps.endLingeringProcesses)(blindKeeper)
        let whileBlind = blindReason == nil && blindKeeper.settings.apps.endLingeringProcesses && endingInFile(blind) == true && !blindKeeper.endsLingeringProcesses
        try? goodRecord?.write(to: blind.answeringURL)
        blindKeeper.reload()
        blindKeeper.save()
        expect(whileBlind && blindKeeper.settings.apps.endLingeringProcesses == !recordOff && endingInFile(blind) == !recordOff && blindKeeper.endsLingeringProcesses == !recordOff,
               "Automatic ending turned on while the record cannot be read: saved on in settings.json, but it does not run; once the record reads again \(recordOff ? "saying off, the switch shows off and settings.json is saved off" : "without an off, it runs")")
    }
    expect(endingStaysOff(endingFailure(lockAt: 2, unlockAt: nil), record: false),
           "Automatic ending turned on, the record's off written away, then neither settings.json nor the record's off put back can be written: the switch off, settings.json as it was and saying off, which holds it off, it does not run, nothing named at quit, off after a restart, and no off waits to be written to the record later")

    // An off waiting to be saved, then an on refused because settings.json reads half
    // edited: the off still waits, and wins over the edit read later.
    let offThenOn = store(#"{"extras":{"outageBadges":true}}"#, AnsweringRecord())
    let offThenOnKeeper = SettingsKeeper(store: offThenOn)
    lock(offThenOn)
    var badgesOff = offThenOnKeeper.settings
    badgesOff.extras.outageBadges = false
    offThenOnKeeper.edit(badgesOff)
    write(offThenOn, #"{ "extras": "#)
    let badgesRefusal = flipOn(\.extras.outageBadges)(offThenOnKeeper)
    write(offThenOn, #"{"extras":{"outageBadges":true},"notch":{"width":90}}"#)
    unlock(offThenOn)
    offThenOnKeeper.reload()
    offThenOnKeeper.save()
    expect(badgesRefusal?.hasPrefix("Outage badges could not be turned on: settings.json is there but cannot be read") == true && !offThenOnKeeper.settings.extras.outageBadges
           && offThenOn.read().settings?.extras.outageBadges == false && offThenOn.read().settings?.notch.width == 90,
           "Outage badges turned off and not saved, then turned on while settings.json reads half edited: the on is refused, the off still waits, and it is saved over the edit read later")

    // The write of an on carries every off still waiting, so none of them waits after it.
    let landed = store(#"{"extras":{"keepAwake":true}}"#, AnsweringRecord())
    let landedKeeper = SettingsKeeper(store: landed)
    var awakeOff = landedKeeper.settings
    awakeOff.extras.keepAwake = false
    landedKeeper.edit(awakeOff)
    let badgesOn = flipOn(\.extras.outageBadges)(landedKeeper)
    let offLanded = landed.read().settings?.extras.keepAwake == false && landed.read().settings?.extras.outageBadges == true
    write(landed, #"{"extras":{"keepAwake":true,"outageBadges":true}}"#)
    landedKeeper.reload()
    landedKeeper.save()
    expect(badgesOn == nil && offLanded && landedKeeper.settings.extras.keepAwake && landed.read().settings?.extras.keepAwake == true,
           "Keep-awake turned off and not saved yet, then outage badges turned on: that write saves the off too, and a later hand edit turning keep-awake back on stands")

    let mixed = store("{}", AnsweringRecord())
    let mixedKeeper = SettingsKeeper(store: mixed)
    lock(mixed)
    var awakeAndSound = mixedKeeper.settings
    awakeAndSound.extras.keepAwake = true
    awakeAndSound.notices.sound = true
    mixedKeeper.edit(awakeAndSound)
    let mixedShown = (awake: mixedKeeper.settings.extras.keepAwake, sound: mixedKeeper.settings.notices.sound)
    write(mixed, #"{"notch":{"width":62}}"#)
    unlock(mixed)
    mixedKeeper.save()
    expect(!mixedShown.awake && mixedShown.sound && !mixedKeeper.settings.extras.keepAwake && mixed.read().settings?.extras.keepAwake == false
           && mixed.read().settings?.notices.sound == true,
           "Keep-awake and the sound turned on together while settings.json cannot be written: keep-awake is refused at once, and the sound, which is no switch, waits and is saved once it can be")

    // MARK: A held card is tied to the grant it was held under

    func request(from home: String, id: String) -> ApprovalRequest? {
        let line = #"{"v":1,"kind":"hook","home":"\#(home)","sentAt":1,"reply":true,"id":"\#(id)","fields":{"session_id":"s"},"request":{"kind":"permission","tool":"Bash","input":{"command":"ls"},"folder":"/w","complete":true}}"#
        return BridgeRequest.decode(Data(line.utf8)).map { ApprovalRequest($0, receivedAt: .now) }
    }
    // Built and held as the app holds a prompt: with the grant the record read now gives it.
    func hold(_ keeper: SettingsKeeper, _ broker: ApprovalBroker, from home: String, id: String) -> (request: ApprovalRequest, reply: RecordingReply)? {
        guard let request = request(from: home, id: id),
              let grant = ApprovalGate.grant(for: request, answering: keeper.answeringNow, front: .elsewhere) else { return nil }
        let reply = RecordingReply()
        guard blocking({ await broker.hold(request, reply: reply, grant: grant) }) else { return nil }
        return (request, reply)
    }
    // Allow once clicked, by the record read at the click; true when an allow went out.
    func click(_ keeper: SettingsKeeper, _ broker: ApprovalBroker, _ held: (request: ApprovalRequest, reply: RecordingReply)) -> Bool {
        let answering = keeper.answeringNow, request = held.request
        let sent = blocking { await broker.answer(.allowOnce, id: request.id, home: request.home, sessionID: request.sessionID, answering: answering) }
        return sent || held.reply.decisions.contains { $0.0 == .allow }
    }
    // A release by the logins Settings shows; true when the card went with no decision.
    func released(_ keeper: SettingsKeeper, _ broker: ApprovalBroker, _ held: (request: ApprovalRequest, reply: RecordingReply)) -> Bool {
        let answering = keeper.answering, id = held.request.id
        let left = blocking { () -> Bool in
            await broker.release(keeping: answering)
            return await broker.requests.contains { $0.id == id }
        }
        return !left && held.reply.decisions.count == 1 && held.reply.decisions.first?.0 == Bridge.Decision.none
    }

    let swapped = folder("held-A")
    let swapStore = store(nil, AnsweringRecord())
    let swapKeeper = SettingsKeeper(store: swapStore)
    let swapOn = turnOnAnswering(swapKeeper, home: swapped, ticket: swapKeeper.stops.ticket) == nil
    let clickBroker = ApprovalBroker(), releaseBroker = ApprovalBroker()
    let forClick = hold(swapKeeper, clickBroker, from: swapped, id: "swap-click")
    let forRelease = hold(swapKeeper, releaseBroker, from: swapped, id: "swap-release")
    try? fm.moveItem(atPath: swapped, toPath: path("held-A-aside"))
    try? fm.createDirectory(atPath: swapped, withIntermediateDirectories: true)
    let swapB = turnOnAnswering(swapKeeper, home: swapped, ticket: swapKeeper.stops.ticket) == nil
    let recordIsB = identity(entry(swapStore, of: swapped)) == Bridge.folderIdentity(swapped) && swapStore.readAnsweringRecord()?.answering.count == 1
    let swapClick = forClick.map { click(swapKeeper, clickBroker, $0) } ?? true
    let swapReleased = forRelease.map { released(swapKeeper, releaseBroker, $0) } ?? false
    expect(swapOn && forClick != nil && swapB && recordIsB && !swapClick && forClick?.reply.decisions.first?.0 == Bridge.Decision.none,
           "A prompt held from folder A, then A moved aside, folder B put at its path and answering confirmed for B: a click on A's card sends no allow, and lets Claude ask")
    expect(forRelease != nil && swapReleased,
           "The same, and the next release of held prompts lets A's card go with no decision")
    let freshBroker = ApprovalBroker()
    let fresh = hold(swapKeeper, freshBroker, from: swapped, id: "swap-fresh")
    expect(fresh.map { click(swapKeeper, freshBroker, $0) } == true,
           "A prompt from B, held after B's own Turn on, is answered")

    for grantRemoved in [false, true] {
        let linkA = folder("link-A-\(grantRemoved)"), linkC = folder("link-C-\(grantRemoved)")
        let linkStore = store(nil, AnsweringRecord())
        let linkKeeper = SettingsKeeper(store: linkStore)
        let bothOn = turnOnAnswering(linkKeeper, home: linkA, ticket: linkKeeper.stops.ticket) == nil
            && turnOnAnswering(linkKeeper, home: linkC, ticket: linkKeeper.stops.ticket) == nil
        let linkClickBroker = ApprovalBroker(), linkReleaseBroker = ApprovalBroker()
        let linkForClick = hold(linkKeeper, linkClickBroker, from: linkA, id: "link-click")
        let linkForRelease = hold(linkKeeper, linkReleaseBroker, from: linkA, id: "link-release")
        try? fm.moveItem(atPath: linkA, toPath: path("link-A-\(grantRemoved)-aside"))
        try? fm.createSymbolicLink(atPath: linkA, withDestinationPath: linkC)
        if grantRemoved, let onlyC = entry(linkStore, of: linkC) {
            try? AnsweringRecord(answering: [onlyC]).encoded().write(to: linkStore.answeringURL)
            linkKeeper.reload()
        }
        let linkClick = linkForClick.map { click(linkKeeper, linkClickBroker, $0) } ?? true
        let linkReleased = linkForRelease.map { released(linkKeeper, linkReleaseBroker, $0) } ?? false
        expect(bothOn && linkForClick != nil && linkForRelease != nil && linkKeeper.answers(home: linkC) && !linkClick
               && linkForClick?.reply.decisions.first?.0 == Bridge.Decision.none && linkReleased,
               "A prompt held from folder A, then A's path made a link to C, another folder answered for\(grantRemoved ? ", and A's grant taken out" : ""): a click on A's card sends no allow, and a release lets it go")
    }

    // The same folder, still with its grant's device and file number, but reached
    // through a link at the path the grant names: the grant was for the path too.
    let through = folder("moved-A")
    let throughStore = store(nil, AnsweringRecord())
    let throughKeeper = SettingsKeeper(store: throughStore)
    let throughOn = turnOnAnswering(throughKeeper, home: through, ticket: throughKeeper.stops.ticket) == nil
    let throughClickBroker = ApprovalBroker(), throughReleaseBroker = ApprovalBroker()
    let throughForClick = hold(throughKeeper, throughClickBroker, from: through, id: "moved-click")
    let throughForRelease = hold(throughKeeper, throughReleaseBroker, from: through, id: "moved-release")
    try? fm.moveItem(atPath: through, toPath: path("moved-A-elsewhere"))
    try? fm.createSymbolicLink(atPath: through, withDestinationPath: path("moved-A-elsewhere"))
    let throughClick = throughForClick.map { click(throughKeeper, throughClickBroker, $0) } ?? true
    let throughReleased = throughForRelease.map { released(throughKeeper, throughReleaseBroker, $0) } ?? false
    expect(throughOn && throughForClick != nil && identity(entry(throughStore, of: through)) == Bridge.folderIdentity(through) && !throughClick
           && throughForClick?.reply.decisions.first?.0 == Bridge.Decision.none && throughReleased,
           "A prompt held from folder A, then A moved and a link to it put at its old path: a click on the card sends no allow, and a release lets it go")

    let steady = folder("steady")
    let steadyStore = store(nil, AnsweringRecord())
    let steadyKeeper = SettingsKeeper(store: steadyStore)
    let steadyOn = turnOnAnswering(steadyKeeper, home: steady, ticket: steadyKeeper.stops.ticket) == nil
    let steadyBroker = ApprovalBroker()
    let steadyHeld = hold(steadyKeeper, steadyBroker, from: steady, id: "steady")
    let steadyAnswering = steadyKeeper.answering
    let steadyKept = blocking { () -> Int in
        await steadyBroker.release(keeping: steadyAnswering)
        return await steadyBroker.requests.count
    }
    let steadyClick = steadyHeld.map { click(steadyKeeper, steadyBroker, $0) } ?? false
    expect(steadyOn && steadyHeld != nil && steadyKept == 1 && steadyClick && steadyHeld?.reply.decisions.first?.0 == .allow,
           "A prompt held and clicked with nothing changed stays through a release and is answered")

    // A sync lets held cards go by the record read then, not by the copy Settings shows,
    // which can lag the file.
    let syncA = folder("sync-A")
    let syncStore = store(nil, AnsweringRecord())
    let syncKeeper = SettingsKeeper(store: syncStore)
    let syncOn = turnOnAnswering(syncKeeper, home: syncA, ticket: syncKeeper.stops.ticket) == nil
    let syncBroker = ApprovalBroker()
    let syncHeld = hold(syncKeeper, syncBroker, from: syncA, id: "sync")
    var syncLogins = AnsweringLogins()
    syncLogins.current = { syncKeeper.answeringNow }
    func syncKeeps(_ copy: Set<AnsweringRecord.Entry>) -> Bool {
        let keeping = syncLogins.sync(copy)
        return blocking { () -> Bool in
            await syncBroker.release(keeping: keeping)
            return await syncBroker.requests.contains { $0.id == "sync" }
        }
    }
    let staleCopy = syncKeeper.answering
    let keptWhileGranted = syncKeeps(staleCopy)
    try? AnsweringRecord().encoded().write(to: syncStore.answeringURL)
    let keptAfterHandEdit = syncKeeps(staleCopy)
    expect(syncOn && syncHeld != nil && !staleCopy.isEmpty && keptWhileGranted && !keptAfterHandEdit && syncLogins.shown == staleCopy
           && syncHeld?.reply.decisions.count == 1 && syncHeld?.reply.decisions.first?.0 == Bridge.Decision.none,
           "A held card at a sync whose copy of the logins still shows its grant, with the grant taken out of the record on disk: let go with no decision, by the record read then; kept while the record still holds it")

    let accented = folder("caf\u{E9}")
    let accentedIdentity = Bridge.folderIdentity(accented) ?? [0, 0]
    let accentedPath = Bridge.loginFolder(accented)
    let asSaved = AnsweringRecord.Entry(folder: accentedPath.decomposedStringWithCanonicalMapping, device: accentedIdentity[0], inode: accentedIdentity[1])
    let otherSpelling = AnsweringRecord.Entry(folder: accentedPath.precomposedStringWithCanonicalMapping, device: accentedIdentity[0], inode: accentedIdentity[1])
    expect(asSaved == otherSpelling && AnsweringRecord.stillGrants([asSaved], asSaved, home: accented) && !AnsweringRecord.stillGrants([asSaved], otherSpelling, home: accented),
           "A card's grant is that grant only to the letter: a record entry whose path differs by code points alone, though Swift counts it equal, does not keep it")

    // MARK: Taking out a leftover entry removes exactly that entry

    let leftA = folder("left-A"), leftB = folder("left-B")
    let leftStore = store(nil, AnsweringRecord())
    let leftKeeper = SettingsKeeper(store: leftStore)
    let leftOn = turnOnAnswering(leftKeeper, home: leftA, ticket: leftKeeper.stops.ticket) == nil
        && turnOnAnswering(leftKeeper, home: leftB, ticket: leftKeeper.stops.ticket) == nil
    let leftEntryA = entry(leftStore, of: leftA), leftEntryB = entry(leftStore, of: leftB)
    try? fm.moveItem(atPath: leftA, toPath: path("left-A-moved"))
    try? fm.createSymbolicLink(atPath: leftA, withDestinationPath: leftB)
    let leftover = AnsweringRecord.unmatched(leftKeeper.answering, homes: [leftA, leftB])
    let leftOutcome = leftover.count == 1 ? leftKeeper.takeOut(leftover[0]) : "not one leftover"
    let leftAfter = leftStore.readAnsweringRecord()?.answering
    expect(leftOn && leftEntryA != nil && leftover == leftEntryA.map { [$0] } && leftOutcome == nil && leftAfter == leftEntryB.map { Set([$0]) }
           && leftKeeper.answers(home: leftB) && SettingsKeeper(store: leftStore).answers(home: leftB),
           "Answering on for A and B, A moved away and a link to B put at A's path: A's entry is listed as matching no login, and taking it out leaves B's entry in the record and B answered, also after a restart")

    let stopA = folder("stop-A"), stopB = folder("stop-B")
    let stopStore = store(nil, AnsweringRecord())
    let stopKeeper = SettingsKeeper(store: stopStore)
    let stopOn = turnOnAnswering(stopKeeper, home: stopA, ticket: stopKeeper.stops.ticket) == nil
        && turnOnAnswering(stopKeeper, home: stopB, ticket: stopKeeper.stops.ticket) == nil
    let stopEntryA = entry(stopStore, of: stopA)
    try? fm.moveItem(atPath: stopA, toPath: path("stop-A-moved"))
    try? fm.createSymbolicLink(atPath: stopA, withDestinationPath: stopB)
    let stopOutcome = stopKeeper.stopAnswering(home: stopB)
    expect(stopOn && stopEntryA != nil && stopOutcome == nil && stopStore.readAnsweringRecord()?.answering == stopEntryA.map { Set([$0]) } && !stopKeeper.answers(home: stopB),
           "Stop answering for B, with A's entry left over and A's path now a link to B: B is stopped, and A's entry, a grant for another folder, stays in the record")

    // The row still shows A's old entry when another folder at that path is turned on.
    let staleA = folder("stale-A")
    let staleStore = store(nil, AnsweringRecord())
    let staleKeeper = SettingsKeeper(store: staleStore)
    let staleOn = turnOnAnswering(staleKeeper, home: staleA, ticket: staleKeeper.stops.ticket) == nil
    try? fm.moveItem(atPath: staleA, toPath: path("stale-A-moved"))
    try? fm.createDirectory(atPath: staleA, withIntermediateDirectories: true)
    let staleRow = AnsweringRecord.unmatched(staleKeeper.answering, homes: [staleA])
    let staleB = turnOnAnswering(staleKeeper, home: staleA, ticket: staleKeeper.stops.ticket) == nil
    let staleOut = staleRow.count == 1 ? staleKeeper.takeOut(staleRow[0]) : "not one leftover"
    expect(staleOn && staleB && staleOut == nil && identity(entry(staleStore, of: staleA)) == Bridge.folderIdentity(staleA) && staleKeeper.answers(home: staleA),
           "Taking out A's leftover entry from a row shown before folder B at the same path was turned on leaves B's entry: the same path with another folder is another entry")

    let goneStore = store(nil, AnsweringRecord())
    let goneKeeper = SettingsKeeper(store: goneStore)
    let gone = folder("left-gone")
    let goneOn = turnOnAnswering(goneKeeper, home: gone, ticket: goneKeeper.stops.ticket) == nil
    try? fm.removeItem(atPath: gone)
    let goneLeft = AnsweringRecord.unmatched(goneKeeper.answering, homes: [])
    let goneOut = goneLeft.count == 1 ? goneKeeper.takeOut(goneLeft[0]) : "not one leftover"
    expect(goneOn && goneOut == nil && goneStore.readAnsweringRecord()?.answering.isEmpty == true,
           "Taking out a leftover entry whose folder is gone takes it out")

    let waitA = folder("wait-A"), waitB = folder("wait-B")
    let waitStore = store(nil, AnsweringRecord())
    let waitKeeper = SettingsKeeper(store: waitStore)
    let waitOn = turnOnAnswering(waitKeeper, home: waitA, ticket: waitKeeper.stops.ticket) == nil
        && turnOnAnswering(waitKeeper, home: waitB, ticket: waitKeeper.stops.ticket) == nil
    let waitEntryA = entry(waitStore, of: waitA), waitEntryB = entry(waitStore, of: waitB)
    try? fm.removeItem(atPath: waitA)
    lock(waitStore)
    let waitOutcome = waitEntryA.map { waitKeeper.takeOut($0) } ?? "no entry"
    let waitShown = waitKeeper.answering
    let waitNamed = waitKeeper.unsavedChanges
    unlock(waitStore)
    waitKeeper.flush()
    expect(waitOn && waitOutcome != nil && waitShown == waitEntryB.map { Set([$0]) } && waitNamed.contains { $0.contains("leftover entry") && $0.contains(waitEntryA?.folder ?? "-") }
           && waitStore.readAnsweringRecord()?.answering == waitEntryB.map { Set([$0]) } && waitKeeper.unsavedChanges.isEmpty,
           "Taking out a leftover entry while the record cannot be written: gone in Settings at once and named at quit, then written as that entry alone once it can be, the other login kept")

    // MARK: A stop takes out the folder's grant wherever its path points

    for waits in [false, true] {
        let roundP = folder("round-P-\(waits)"), roundQ = path("round-Q-\(waits)"), other = folder("round-other-\(waits)")
        let roundStore = store(nil, AnsweringRecord())
        let roundKeeper = SettingsKeeper(store: roundStore)
        let roundOn = turnOnAnswering(roundKeeper, home: roundP, ticket: roundKeeper.stops.ticket) == nil
            && turnOnAnswering(roundKeeper, home: other, ticket: roundKeeper.stops.ticket) == nil
        let otherEntry = entry(roundStore, of: other)
        try? fm.moveItem(atPath: roundP, toPath: roundQ)
        if waits { lock(roundStore) }
        let roundStop = roundKeeper.stopAnswering(home: roundQ)
        try? fm.moveItem(atPath: roundQ, toPath: roundP)
        if waits {
            unlock(roundStore)
            roundKeeper.flush()
        }
        let roundBroker = ApprovalBroker()
        let roundRequest = request(from: roundP, id: "round-\(waits)")
        let roundHeld = roundRequest.flatMap { ApprovalGate.grant(for: $0, answering: roundKeeper.answeringNow, front: .elsewhere) }
        let roundReply = RecordingReply()
        if let roundRequest { _ = blocking { await roundBroker.hold(roundRequest, reply: roundReply, grant: roundHeld) } }
        let roundAnswering = roundKeeper.answeringNow
        let roundClick = roundRequest.map { request in
            blocking { await roundBroker.answer(.allowOnce, id: request.id, home: request.home, sessionID: request.sessionID, answering: roundAnswering) }
        } ?? true
        let restart = SettingsKeeper(store: roundStore)
        expect(roundOn && (roundStop == nil) != waits && roundHeld == nil && !roundClick && !roundReply.decisions.contains { $0.0 == .allow }
               && !roundKeeper.answers(home: roundP) && !restart.answers(home: roundP)
               && AnsweringRecord.unmatched(roundKeeper.answering, homes: [roundP, other]).isEmpty
               && roundStore.readAnsweringRecord()?.answering == otherEntry.map { Set([$0]) },
               "Answering on for folder A at P, A moved to Q, Stop answering for the login at Q\(waits ? " while the record cannot be written, written once it can" : ""), A moved back to P: not held, a click allows nothing, also after a restart, no leftover row, and another login's entry kept")
    }

    // Stop pressed for the login reached through P, a link to Q: B's grant at Q goes, A's
    // leftover entry spelled as P stays, with its own row.
    for waits in [false, true] {
        let viaP = folder("via-P-\(waits)"), viaQ = folder("via-Q-\(waits)")
        let spelledP = Bridge.loginFolder(viaP)
        let viaStore = store(nil, AnsweringRecord())
        let viaKeeper = SettingsKeeper(store: viaStore)
        let viaOn = turnOnAnswering(viaKeeper, home: viaP, ticket: viaKeeper.stops.ticket) == nil
            && turnOnAnswering(viaKeeper, home: viaQ, ticket: viaKeeper.stops.ticket) == nil
        let entryA = entry(viaStore, of: viaP), entryB = entry(viaStore, of: viaQ)
        try? fm.moveItem(atPath: viaP, toPath: path("via-P-\(waits)-aside"))
        try? fm.createSymbolicLink(atPath: viaP, withDestinationPath: viaQ)
        if waits { lock(viaStore) }
        let viaStop = viaKeeper.stopAnswering(home: spelledP)
        let viaShown = viaKeeper.answering
        if waits {
            unlock(viaStore)
            viaKeeper.flush()
        }
        let viaRestart = SettingsKeeper(store: viaStore)
        let onlyA = entryA.map { Set([$0]) }
        expect(viaOn && entryA?.folder == spelledP && entryB != nil && (viaStop == nil) != waits && viaShown == onlyA && viaStore.readAnsweringRecord()?.answering == onlyA
               && !viaKeeper.answers(home: viaQ) && !viaRestart.answers(home: viaQ) && AnsweringRecord.unmatched(viaRestart.answering, homes: [viaP, viaQ]) == entryA.map { [$0] },
               "Answering on for A at P and B at Q, A moved aside and a link at P to Q, Stop answering for the login reached through P\(waits ? " while the record cannot be written, written once it can" : ""): B's entry is out, and A's leftover entry stays, with its own row")
    }

    // MARK: A refused Turn on says when an earlier grant still answers

    let earlyA = folder("early-A"), earlyB = folder("early-B"), earlyC = folder("early-C")
    let earlyStore = store(nil, AnsweringRecord())
    let earlyKeeper = SettingsKeeper(store: earlyStore)
    let earlyOn = [earlyA, earlyB, earlyC].allSatisfy { turnOnAnswering(earlyKeeper, home: $0, ticket: earlyKeeper.stops.ticket) == nil }
    let early = earlyKeeper.stops.ticket
    earlyKeeper.stopAnswering(home: earlyC)
    let overtaken = turnOnAnswering(earlyKeeper, home: earlyA, ticket: early)
    let stillLine = "still answers for this login under its earlier Turn on"
    expect(earlyOn && earlyKeeper.answers(home: earlyA) && overtaken?.hasPrefix("The answering entry was written to settings.json in") == true
           && overtaken?.contains(stillLine) == true && overtaken?.contains("does not answer") == false,
           "A second Turn on for A that a stop for another login overtook says A still answers under its earlier Turn on, not that it does not answer")
    lock(earlyStore)
    earlyKeeper.stopAnswering(home: earlyB)
    let unwritable = turnOnAnswering(earlyKeeper, home: earlyA, ticket: earlyKeeper.stops.ticket)
    let unwritableAnswers = earlyKeeper.answers(home: earlyA)
    unlock(earlyStore)
    expect(unwritableAnswers && unwritable?.contains(stillLine) == true && unwritable?.contains("does not answer") == false,
           "A second Turn on for A whose record write fails says A still answers under its earlier Turn on")
    let movedA = folder("moved-A"), movedB = folder("moved-B"), movedLink = path("moved-L")
    try? fm.createSymbolicLink(atPath: movedLink, withDestinationPath: movedA)
    let movedStore = store(nil, AnsweringRecord())
    let movedKeeper = SettingsKeeper(store: movedStore)
    let movedOn = turnOnAnswering(movedKeeper, home: movedA, ticket: movedKeeper.stops.ticket) == nil
    try? fm.removeItem(at: ClaudeIntegration.settingsURL(home: URL(fileURLWithPath: movedA)))
    let movedApplied = (try? ClaudeIntegration.installPlan(.answering, login: .init(home: movedLink), bridge: answeringHelper, version: version)).flatMap { try? ClaudeIntegration.apply($0) }
    try? fm.removeItem(atPath: movedLink)
    try? fm.createSymbolicLink(atPath: movedLink, withDestinationPath: movedB)
    let movedOutcome = movedApplied.map { movedKeeper.finished($0, ticket: movedKeeper.stops.ticket) } ?? nil
    expect(movedOn && movedApplied?.wrote == true && movedKeeper.answers(home: movedA)
           && movedOutcome?.contains("still answers for that folder under its earlier Turn on") == true && movedOutcome?.contains("does not answer") == false,
           "A second Turn on for A through a link pointed at B before the app's side: the message says A still answers under its earlier Turn on")

    // MARK: The login lists are spelled again only where they are taken in

    // A path under /private that also reads without it, which Foundation's spelling
    // looks up on disk.
    let bare = Bridge.loginFolder(base.path)
    let later = bare + "/spelled-later"
    try? fm.createDirectory(atPath: later, withIntermediateDirectories: true)
    var asText = IntegrationSettings()
    asText.setLogins(.hooks, ["/private" + later])
    expect(fm.fileExists(atPath: "/private" + later) && asText.claudeHooks.count == 1 && asText.claudeHooks.first?.utf8.elementsEqual(("/private" + later).utf8) == true,
           "Setting a login list, as a waiting switch is put back, keeps each entry as text: nothing is spelled again by looking on disk")
    let lateFolder = bare + "/appears-later"
    let lateSpelling = "/private" + lateFolder
    let listStore = store(#"{"integrations":{"claudeHooks":["\#(lateSpelling)"]}}"#, AnsweringRecord())
    let listKeeper = SettingsKeeper(store: listStore)
    try? fm.createDirectory(atPath: lateFolder, withIntermediateDirectories: true)
    var louder = listKeeper.settings
    louder.notices.sound = true
    listKeeper.edit(louder)
    let listSaved = listKeeper.save()
    let listRaw = fm.contents(atPath: listStore.settingsURL.path)
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        .flatMap { $0["integrations"] as? [String: Any] }
        .flatMap { $0["claudeHooks"] as? [String] } ?? []
    expect(listSaved && fm.fileExists(atPath: lateSpelling) && listRaw.count == 1 && listRaw.first?.utf8.elementsEqual(lateSpelling.utf8) == true,
           "An events entry is not spelled again by an unrelated edit: its folder appearing on disk meanwhile does not rewrite it in settings.json")

    runListTurnOnChecks(base: base.appendingPathComponent("lists"), store: store)
}

/// A login list's Turn on or Repair is done only when settings.json holds the login's
/// folder to the letter, written or read in that call; and the status line and events
/// are taken only from a login in that kind's list.
@MainActor private func runListTurnOnChecks(base: URL, store: (String?, AnsweringRecord?) -> SettingsStore) {
    let fm = FileManager.default
    func path(_ name: String) -> String { base.appendingPathComponent(name).path }
    func folder(_ name: String) -> String {
        try? fm.createDirectory(atPath: path(name), withIntermediateDirectories: true)
        return path(name)
    }
    func link(_ at: String, to target: String) {
        try? fm.removeItem(atPath: at)
        try? fm.createSymbolicLink(atPath: at, withDestinationPath: target)
    }
    func lock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path) }
    func unlock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path) }
    func write(_ store: SettingsStore, _ text: String) { try? Data(text.utf8).write(to: store.settingsURL) }
    func key(_ part: ClaudeIntegration.Part) -> String { part == .hooks ? "claudeHooks" : "claudeStatusLine" }
    func name(_ part: ClaudeIntegration.Part) -> String { part == .hooks ? "events" : "status line" }
    /// The list in settings.json as its bytes spell it; nil when there is no such list.
    func raw(_ store: SettingsStore, _ part: ClaudeIntegration.Part) -> [String]? {
        fm.contents(atPath: store.settingsURL.path)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { $0["integrations"] as? [String: Any] }
            .flatMap { $0[key(part)] as? [String] }
    }
    func exactly(_ entries: some Collection<String>, _ wanted: [String]) -> Bool {
        entries.count == wanted.count && wanted.allSatisfy { one in entries.contains { $0.utf8.elementsEqual(one.utf8) } }
    }
    @discardableResult
    func turn(_ keeper: SettingsKeeper, _ part: ClaudeIntegration.Part, _ action: ClaudeIntegration.Installed.Action, _ home: String) -> String? {
        keeper.finished(part, action, login: .init(home: home), ticket: keeper.stops.ticket)
    }
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)

    // MARK: A Turn on or Repair is done only when the file holds the folder

    // The list as last read lacks the login; the file gets it back from outside (a
    // restored copy), with no reload; Turn off. The off must reach the file.
    for part in [ClaudeIntegration.Part.statusLine, .hooks] {
        let home = folder("restored-\(key(part))")
        let real = Bridge.loginFolder(home)
        let file = store("{}", AnsweringRecord())
        let keeper = SettingsKeeper(store: file)
        write(file, #"{"integrations":{"\#(key(part))":["\#(real)"]},"notices":{"sound":true}}"#)
        let restored = exactly(raw(file, part) ?? [], [real])
        let message = turn(keeper, part, .turnOff, home)
        let waits = keeper.needsSave
        let saved = keeper.save()
        keeper.reload()
        let restart = SettingsKeeper(store: file)
        expect(restored && message == nil && waits && saved && (raw(file, part) ?? []).isEmpty
               && !keeper.settings.integrations.isOn(part, home: home) && keeper.unsavedChanges.isEmpty
               && !restart.settings.integrations.isOn(part, home: home) && restart.settings.notices.sound,
               "Turn off for the \(name(part)) of a login that a restored settings.json lists again, before any reload: the off is saved, a reload does not bring the login back, it is off after a restart, and the file's other values are kept")
    }

    // The review's M4 steps: on in memory and in the file as last read; an outside edit
    // takes the login out, with no reload; Turn on or Repair, with settings.json
    // writable or not.
    for part in [ClaudeIntegration.Part.statusLine, .hooks] {
        for action in [ClaudeIntegration.Installed.Action.turnOn, .repair] {
            for locked in [false, true] {
                let home = folder("stale-\(key(part))-\(action)-\(locked)")
                let real = Bridge.loginFolder(home)
                let file = store("{}", AnsweringRecord())
                let keeper = SettingsKeeper(store: file)
                let firstOn = turn(keeper, part, .turnOn, home) == nil && exactly(raw(file, part) ?? [], [real])
                write(file, #"{"notices":{"sound":true}}"#)
                if locked { lock(file) }
                let message = turn(keeper, part, action, home)
                let inFile = raw(file, part) ?? []
                let shown = keeper.settings.integrations.logins(part)
                keeper.flush()
                let quit = keeper.unsavedChanges
                unlock(file)
                keeper.save()
                let restart = SettingsKeeper(store: file)
                let label = action == .repair ? "Repair" : "Turn on"
                if locked {
                    expect(firstOn && message?.hasPrefix("\(part == .hooks ? "Claude events" : "The Claude status line") for \(real) could not be turned on: settings.json could not be written") == true
                           && shown.isEmpty && inFile.isEmpty && quit.isEmpty && !keeper.needsSave && raw(file, part) == nil
                           && !restart.settings.integrations.isOn(part, home: home) && restart.settings.notices.sound,
                           "The review's M4 steps for the \(name(part)) with \(label), settings.json not writable: on in Settings and in the file as last read, an outside edit takes the login out, \(label): refused with the reason, off in Settings, nothing waits, nothing named at quit, and off after a restart")
                } else {
                    expect(firstOn && message == nil && exactly(inFile, [real]) && exactly(shown, [real]) && quit.isEmpty && !keeper.needsSave
                           && restart.settings.integrations.isOn(part, home: home) && restart.settings.notices.sound,
                           "The review's M4 steps for the \(name(part)) with \(label): on in Settings and in the file as last read, an outside edit takes the login out, \(label) says done only once settings.json holds the login's folder again, Settings agrees, nothing named at quit, and the outside edit's other change kept")
                }
            }
        }
    }

    // The review's M5 steps: the file lists only P, a link to Q; Turn off while
    // settings.json cannot be written; Turn on for Q, refused; access back, Turn on for
    // Q; P pointed elsewhere.
    for part in [ClaudeIntegration.Part.statusLine, .hooks] {
        let q = folder("m5-\(key(part))-Q"), r = folder("m5-\(key(part))-R"), p = path("m5-\(key(part))-P")
        link(p, to: q)
        let realQ = Bridge.loginFolder(q)
        let onlyP = #"{"integrations":{"\#(key(part))":["\#(p)"]}}"#
        let file = store(onlyP, AnsweringRecord())
        let keeper = SettingsKeeper(store: file)
        lock(file)
        turn(keeper, part, .turnOff, q)
        let offWaits = keeper.needsSave && !keeper.settings.integrations.isOn(part, home: q)
        let refusal = turn(keeper, part, .turnOn, q)
        let afterRefusal = keeper.settings.integrations.logins(part)
        expect(offWaits && refusal?.contains("could not be turned on: settings.json could not be written") == true && exactly(afterRefusal, [p]) && !keeper.needsSave
               && exactly(raw(file, part) ?? [], [p]),
               "The review's M5 steps for the \(name(part)), up to the refusal: the file lists only P, a link to Q; Turn off while settings.json cannot be written; Turn on for Q is refused, and the list in Settings is the file's again, with nothing in memory only and no off waiting")
        unlock(file)
        let second = turn(keeper, part, .turnOn, q)
        let afterOn = (file: raw(file, part) ?? [], shown: keeper.settings.integrations.logins(part), unsaved: keeper.needsSave)
        expect(second == nil && exactly(afterOn.file, [realQ]) && exactly(afterOn.shown, [realQ]) && !afterOn.unsaved,
               "The review's M5 steps for the \(name(part)), access back: Turn on for Q leaves exactly Q in settings.json and in Settings, P gone, and no off waiting")
        link(p, to: r)
        keeper.reload()
        keeper.save()
        keeper.flush()
        expect(exactly(raw(file, part) ?? [], [realQ]) && exactly(keeper.settings.integrations.logins(part), [realQ]) && keeper.unsavedChanges.isEmpty,
               "The review's M5 steps for the \(name(part)), last: P pointed elsewhere afterwards changes nothing, in the file or in Settings")

        // The loss case: the P-only file written again with other spacing before access
        // comes back. Only while the owner's off is still the latest word is it saved
        // empty.
        link(p, to: q)
        for onAfterOff in [true, false] {
            let loss = store(onlyP, AnsweringRecord())
            let lossKeeper = SettingsKeeper(store: loss)
            lock(loss)
            turn(lossKeeper, part, .turnOff, q)
            if onAfterOff { turn(lossKeeper, part, .turnOn, q) }
            write(loss, #"{ "integrations" : { "\#(key(part))" : [ "\#(p)" ] } }"#)
            unlock(loss)
            lossKeeper.reload()
            lossKeeper.save()
            lossKeeper.flush()
            let kept = raw(loss, part) ?? []
            expect(onAfterOff ? exactly(kept, [p]) && exactly(lossKeeper.settings.integrations.logins(part), [p]) : kept.isEmpty,
                   onAfterOff
                       ? "The review's M5 loss case for the \(name(part)): Turn off and a refused Turn on for Q while settings.json cannot be written, the P-only file written again with other spacing, access back: the list is not saved empty, P is still there"
                       : "The \(name(part)) turned off for Q through the P-only file while settings.json cannot be written, the file written again with other spacing, access back: the owner's off is the latest word, so it is saved")
        }

        // An off waiting for P, then a successful Turn on for the folder P named at the
        // off: that off is retired, so a later hand edit putting P back stands.
        let retired = store(onlyP, AnsweringRecord())
        let retiredKeeper = SettingsKeeper(store: retired)
        lock(retired)
        turn(retiredKeeper, part, .turnOff, p)
        unlock(retired)
        let retiredOn = turn(retiredKeeper, part, .turnOn, q)
        write(retired, #"{"integrations":{"\#(key(part))":["\#(p)","\#(realQ)"]},"notices":{"sound":true}}"#)
        retiredKeeper.reload()
        retiredKeeper.save()
        expect(retiredOn == nil && exactly(raw(retired, part) ?? [], [p, realQ]) && retiredKeeper.settings.notices.sound,
               "The \(name(part)) turned off through P, a link to Q, while settings.json cannot be written, then turned on for Q once it can: the off is retired, and a later hand edit putting P back stands")

        // The file already holds exactly Q: the Turn on reads it, writes nothing, and the
        // off waiting for Q is retired.
        let onlyQ = #"{"integrations":{"\#(key(part))":["\#(realQ)"]}}"#
        let confirmed = store(onlyQ, AnsweringRecord())
        let confirmedKeeper = SettingsKeeper(store: confirmed)
        lock(confirmed)
        turn(confirmedKeeper, part, .turnOff, q)
        unlock(confirmed)
        let confirmedBytes = fm.contents(atPath: confirmed.settingsURL.path)
        let confirmedOn = turn(confirmedKeeper, part, .turnOn, q)
        let confirmedShown = confirmedKeeper.settings.integrations.logins(part)
        confirmedKeeper.save()
        expect(confirmedOn == nil && fm.contents(atPath: confirmed.settingsURL.path) == confirmedBytes && exactly(confirmedShown, [realQ]) && !confirmedKeeper.needsSave,
               "The \(name(part)) turned off for Q while settings.json cannot be written, then turned on once it can, with the file still holding exactly Q: done with nothing written, on in Settings, and the off no longer waits")

        // The same with the off pressed through P: once the Turn on is done with nothing
        // written, no part of that off waits, so a later hand edit putting P back stands.
        let throughP = store(onlyP, AnsweringRecord())
        let throughPKeeper = SettingsKeeper(store: throughP)
        lock(throughP)
        turn(throughPKeeper, part, .turnOff, p)
        write(throughP, onlyQ)
        unlock(throughP)
        let throughPBytes = fm.contents(atPath: throughP.settingsURL.path)
        let throughPOn = turn(throughPKeeper, part, .turnOn, q)
        let throughPUnwritten = fm.contents(atPath: throughP.settingsURL.path) == throughPBytes
        write(throughP, #"{"integrations":{"\#(key(part))":["\#(p)","\#(realQ)"]},"notices":{"sound":true}}"#)
        throughPKeeper.reload()
        throughPKeeper.save()
        expect(throughPOn == nil && throughPUnwritten && exactly(raw(throughP, part) ?? [], [p, realQ]) && throughPKeeper.settings.notices.sound,
               "The \(name(part)) turned off through P, a link to Q, while settings.json cannot be written, the file then holding exactly Q, and Turn on for Q done with nothing written: a later hand edit putting P back stands")

        // The file spells the folder with other Unicode code points for the same letters.
        // The app reads every list entry as one spelling (`IntegrationSettings.logins`),
        // so the file as the app reads it holds the folder to the letter: done, and the
        // same after a restart.
        let accented = folder("caf\u{e9}-\(key(part))")
        let realAccented = Bridge.loginFolder(accented)
        let composed = realAccented.precomposedStringWithCanonicalMapping
        let otherForm = composed.utf8.elementsEqual(realAccented.utf8) ? realAccented.decomposedStringWithCanonicalMapping : composed
        let otherSpelling = store(#"{"integrations":{"\#(key(part))":["\#(otherForm)"]}}"#, AnsweringRecord())
        let otherSpellingKeeper = SettingsKeeper(store: otherSpelling)
        let otherSpellingOn = turn(otherSpellingKeeper, part, .turnOn, accented)
        expect(!otherForm.utf8.elementsEqual(realAccented.utf8) && otherSpellingOn == nil
               && exactly(otherSpellingKeeper.settings.integrations.logins(part), [realAccented])
               && exactly(SettingsKeeper(store: otherSpelling).settings.integrations.logins(part), [realAccented]),
               "The \(name(part)) listed in settings.json with other Unicode code points for the folder's letters: Turn on is done, and Settings holds the folder to the letter, also after a restart")
    }

    // MARK: The status line and events are taken only from a login in that list

    let a = folder("intake-A"), b = folder("intake-B")
    let realA = Bridge.loginFolder(a), realB = Bridge.loginFolder(b)
    expect(SessionEvidenceStore.takes(.hook, folder: realA, statusLine: [], hooks: [realA]) && !SessionEvidenceStore.takes(.statusline, folder: realA, statusLine: [], hooks: [realA])
           && !SessionEvidenceStore.takes(.statusline, folder: realB, statusLine: [realA], hooks: [realB]) && SessionEvidenceStore.takes(.statusline, folder: realB, statusLine: [realB], hooks: [])
           && !SessionEvidenceStore.takes(.hook, folder: "/x/caf\u{e9}", statusLine: [], hooks: ["/x/cafe\u{301}"]) && !SessionEvidenceStore.takes(.hook, folder: realA, statusLine: [realA], hooks: []),
           "A status line is taken only from a login in the status line list, and an event only from one in the events list, to the letter")
    let intake = store("{}", AnsweringRecord())
    let intakeKeeper = SettingsKeeper(store: intake)
    let eventsOn = turn(intakeKeeper, .hooks, .turnOn, a) == nil
    lock(intake)
    let lineRefused = turn(intakeKeeper, .statusLine, .turnOn, b) != nil
    unlock(intake)
    let hub = SessionEvidenceHub()
    let lists = intakeKeeper.settings.integrations
    let now = Date()
    func line(_ home: String, session: String) -> BridgeMessage {
        BridgeMessage(kind: .statusline, home: home, sentAt: now, fields: [
            "session_id": .text(session), "session_name": .text("from \(session)"), "context_window.context_window_size": .number(200_000),
            "context_window.total_input_tokens": .number(50_000), "rate_limits.five_hour.used_percentage": .number(40),
            "rate_limits.five_hour.resets_at": .number(now.addingTimeInterval(3_600).timeIntervalSince1970)
        ])
    }
    func event(_ home: String, session: String) -> BridgeMessage {
        BridgeMessage(kind: .hook, home: home, sentAt: now, fields: ["session_id": .text(session), "hook_event_name": .text("UserPromptSubmit")])
    }
    let fromB = line(b, session: "sb"), lineFromA = line(a, session: "sa-line"), eventFromA = event(a, session: "sa"), laterFromA = event(a, session: "sa2")
    let afterLine = blocking {
        await hub.take(from: lists)
        await hub.ingest(fromB, receivedAt: now)
        await hub.ingest(lineFromA, receivedAt: now)
        return await hub.snapshot(now: now)
    }
    let session = AgentSession(id: "claude:sb", providerID: "claude", cwd: "/w", lastActive: now.addingTimeInterval(-60), state: .idle, model: nil, branch: nil, gauges: [], completionSignal: false)
    expect(eventsOn && lineRefused && afterLine == SessionEvidenceStore() && afterLine.statusLine(for: "sb", now: now) == nil && afterLine.applied(to: session, now: now) == session
           && afterLine.rateLimitGauges(home: b, name: "B", account: "b", now: now).isEmpty && afterLine.lastHeard(home: b, kind: .statusline) == nil,
           "Events on for A and the status line refused for B: a status line from B, or from A whose status line is off, changes nothing: no title, context meter, quota reading or last heard")
    let afterEvent = blocking {
        await hub.ingest(eventFromA, receivedAt: now)
        return await hub.snapshot(now: now)
    }
    turn(intakeKeeper, .hooks, .turnOff, a)
    let afterOff = blocking { [settings = intakeKeeper.settings.integrations] in
        await hub.take(from: settings)
        let dropped = await hub.snapshot(now: now)
        await hub.ingest(laterFromA, receivedAt: now)
        return (dropped, await hub.snapshot(now: now))
    }
    expect(afterEvent.mark(for: "sa", now: now)?.lifecycle == .working && afterEvent.lastHeard(home: a, kind: .hook) != nil,
           "Events on for A: an event from A is taken")
    expect(afterOff.0.mark(for: "sa", now: now) == nil && afterOff.0.lastHeard(home: a, kind: .hook) == nil && afterOff.1.mark(for: "sa2", now: now) == nil,
           "Events turned off for A: what A sent before no longer shows, and what it sends after is dropped")
}

/// Another writer between the app's read of the record and its write, run from

/// `SettingsStore.beforeAnsweringWrite`: each call takes the next change, which is
/// given the file as it is then and returns what is written in its place.
private final class Meanwhile: @unchecked Sendable {
    var changes: [(Data?) -> Data] = []
    var url: URL?
    private(set) var fired = 0
    /// The file as the last change found it.
    private(set) var found: Data?

    func run() {
        guard let url, !changes.isEmpty else { return }
        found = try? Data(contentsOf: url)
        guard (try? changes.removeFirst()(found).write(to: url)) != nil else { return }
        fired += 1
    }
}

/// Counts the writes of both files, from `SettingsStore.beforeAnsweringWrite` and
/// `beforeSettingsWrite`, and runs `onCall` with each count.
private final class WriteCount: @unchecked Sendable {
    var onCall: (Int) -> Void = { _ in }
    private(set) var calls = 0

    func run() {
        calls += 1
        onCall(calls)
    }
}

/// Start a new record, stops through links, files that cannot be looked up, a quit
/// after a dropped window change, change detection, a waiting on for automatic
/// ending, and a record written by someone else between the app's read and write.
@MainActor private func runRecordEdgeChecks(
    root: URL,
    logins: (String, String),
    store: (String?, AnsweringRecord?) -> SettingsStore,
    record: ([String], Bool) -> AnsweringRecord
) {
    let fm = FileManager.default
    let (a, b) = logins
    let junk = Data("not a record".utf8)
    func handEdit(_ store: SettingsStore, _ data: Data) { try? data.write(to: store.answeringURL) }
    func lock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path) }
    func shut(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.directory.path) }
    func unlock(_ store: SettingsStore) { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path) }
    func stopLine(_ home: String) -> String { "Answering permission prompts for \(home): stopped, but after a restart it could answer again" }
    func isLink(_ url: URL) -> Bool { (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil }
    let otherLine = "Other changes made in Settings"

    // MARK: Start a new record leaves everything off

    let fresh = store(#"{"apps":{"endLingeringProcesses":false}}"#, record([a, b], false))
    let freshKeeper = SettingsKeeper(store: fresh)
    handEdit(fresh, junk)
    freshKeeper.reload()
    var freshOn = freshKeeper.settings
    freshOn.apps.endLingeringProcesses = true
    freshKeeper.edit(freshOn)
    freshKeeper.save()
    let freshSavedOn = endingInFile(fresh) == true
    freshKeeper.stopAnswering(home: a)
    let freshTicket = freshKeeper.stops.ticket
    let freshStarted = freshKeeper.startNewRecord()
    freshKeeper.save()
    let freshTurnOn = turnOnAnswering(freshKeeper, home: b, ticket: freshTicket)
    freshKeeper.flush()
    let freshRestart = SettingsKeeper(store: fresh)
    expect(freshSavedOn && freshStarted == nil && !freshKeeper.endsLingeringProcesses && !freshKeeper.settings.apps.endLingeringProcesses
           && fresh.readAnsweringRecord() == AnsweringRecord(answering: [], endingOff: true) && endingInFile(fresh) == false
           && !freshRestart.endsLingeringProcesses && freshKeeper.unsavedChanges.isEmpty,
           "Start a new record with automatic ending turned on in Settings and waiting to be written: the on is dropped, so automatic ending is off in the new record, in memory, in settings.json and after a restart, and the quit question names nothing")
    expect(freshTurnOn != nil && freshKeeper.answering.isEmpty && freshRestart.answering.isEmpty,
           "A Turn on that began before Start a new record cannot answer when it finishes")
    var freshAgain = freshKeeper.settings
    freshAgain.apps.endLingeringProcesses = true
    freshKeeper.edit(freshAgain)
    freshKeeper.save()
    expect(turnOnAnswering(freshKeeper, home: b, ticket: freshKeeper.stops.ticket) == nil && freshKeeper.answers(home: b) && freshKeeper.endsLingeringProcesses,
           "After Start a new record, the owner's next Turn on answers, and automatic ending turned on in Settings runs")

    let mended = store(#"{"apps":{"endLingeringProcesses":false}}"#, record([], true))
    let mendedKeeper = SettingsKeeper(store: mended)
    let mendedBytes = fm.contents(atPath: mended.answeringURL.path) ?? Data()
    handEdit(mended, junk)
    mendedKeeper.reload()
    var mendedOn = mendedKeeper.settings
    mendedOn.apps.endLingeringProcesses = true
    mendedKeeper.edit(mendedOn)
    handEdit(mended, mendedBytes)
    let mendedOutcome = mendedKeeper.startNewRecord()
    let mendedNames = (try? fm.contentsOfDirectory(atPath: mended.directory.path)) ?? []
    expect(mendedOutcome == nil && !mendedNames.contains { $0.hasPrefix("answering.unreadable") } && !mendedKeeper.endsLingeringProcesses
           && !mendedKeeper.settings.apps.endLingeringProcesses && mended.readAnsweringRecord()?.endingOff == true,
           "A record that reads again by the time Start a new record is pressed is not replaced, and an on turned on while it could not be read is not written over it")

    // MARK: A stop that waits stays with the folder it was pressed for

    let linkRoot = root.appendingPathComponent("relinks")
    let folderA = linkRoot.appendingPathComponent("A").path, folderB = linkRoot.appendingPathComponent("B").path
    let link = linkRoot.appendingPathComponent("L").path
    for folder in [folderA, folderB] { try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true) }
    func pointLink(to target: String?) {
        try? fm.removeItem(atPath: link)
        if let target { try? fm.createSymbolicLink(atPath: link, withDestinationPath: target) }
    }
    for removed in [false, true] {
        pointLink(to: folderA)
        let moving = store(nil, record([folderA, folderB], false))
        let movingKeeper = SettingsKeeper(store: moving)
        lock(moving)
        let outcome = movingKeeper.stopAnswering(home: link)
        pointLink(to: removed ? nil : folderB)
        movingKeeper.reload()
        movingKeeper.flush()
        let lockedState = (a: movingKeeper.answers(home: folderA), b: movingKeeper.answers(home: folderB), quit: movingKeeper.unsavedChanges)
        unlock(moving)
        movingKeeper.flush()
        let restart = SettingsKeeper(store: moving)
        expect(outcome != nil && !lockedState.a && lockedState.b && lockedState.quit == [stopLine(link)],
               "A stop through a link to A that cannot be written, the link then \(removed ? "taken away" : "pointed at B"): A stays off, B still answers, and the quit question names the stop")
        expect(moving.readAnsweringRecord() == record([folderB], false) && movingKeeper.unsavedChanges.isEmpty && !restart.answers(home: folderA) && restart.answers(home: folderB),
               "Once the record can be written (the link \(removed ? "taken away" : "pointed at B")), A is taken out and B is left in, and only then does the quit question name nothing")
    }

    let accented = linkRoot.appendingPathComponent("caf\u{E9}").path
    try? fm.createDirectory(atPath: accented, withIntermediateDirectories: true)
    let accentStore = store(nil, record([accented], false))
    let accentKeeper = SettingsKeeper(store: accentStore)
    let accentBytes = fm.contents(atPath: accentStore.answeringURL.path) ?? Data()
    handEdit(accentStore, junk)
    accentKeeper.reload()
    // `Bridge.loginFolder` spells é as e and an accent; this home spells it as one code
    // point, a name Swift counts as equal to the folder's.
    accentKeeper.stopAnswering(home: Bridge.loginFolder(accented).precomposedStringWithCanonicalMapping)
    handEdit(accentStore, accentBytes)
    accentKeeper.reload()
    expect(accentKeeper.answering.isEmpty && accentStore.readAnsweringRecord()?.answering.isEmpty == true,
           "A stop pressed while the record can't be read, for a folder whose name has an accent, takes out its entry once the record reads again, whichever way the entry spells the accent")

    let spelled = store(nil, nil)
    let spelledIdentity = Bridge.folderIdentity(a) ?? [0, 0]
    handEdit(spelled, Data(#"{"version":1,"answering":[{"folder":"\#(Bridge.loginFolder(a))/.","device":\#(spelledIdentity[0]),"inode":\#(spelledIdentity[1])}],"endLingeringProcessesOff":false}"#.utf8))
    let spelledKeeper = SettingsKeeper(store: spelled)
    let spelledBefore = spelledKeeper.answers(home: a)
    lock(spelled)
    spelledKeeper.stopAnswering(home: a)
    let spelledWaiting = spelledKeeper.answers(home: a)
    unlock(spelled)
    spelledKeeper.flush()
    expect(spelledBefore && !spelledWaiting && spelled.readAnsweringRecord()?.answering.isEmpty == true && spelledKeeper.unsavedChanges.isEmpty,
           "An entry spelled another way that names the login when the stop is pressed is taken out by it, while it waits and once written")

    // MARK: A file that cannot be looked up is not a missing file

    let closed = store("{}", record([a], false))
    let closedKeeper = SettingsKeeper(store: closed)
    shut(closed)
    let closedOutcome = closedKeeper.stopAnswering(home: a)
    closedKeeper.reload()
    closedKeeper.flush()
    let closedQuit = closedKeeper.unsavedChanges
    var closedFirst = false
    let closedLaunch = SettingsKeeper(store: closed) { _, first in closedFirst = first }
    let closedSettingsRead = closed.read().settings != nil
    unlock(closed)
    expect(closedOutcome != nil && !closedKeeper.answers(home: a) && closedQuit == [stopLine(a)],
           "With the app's folder closed to search, a stop is not counted as written: it is off at once and named at quit")
    expect(!closedLaunch.recordReadable && closedLaunch.answering.isEmpty && !closedLaunch.endsLingeringProcesses && !closedFirst && !closedSettingsRead,
           "A launch with the folder closed to search reads neither file: nothing answered, automatic ending off, and it is not taken for a first launch")
    closedKeeper.flush()
    expect(closedKeeper.unsavedChanges.isEmpty && closed.readAnsweringRecord()?.answering.isEmpty == true && !SettingsKeeper(store: closed).answers(home: a),
           "Once access returns, the stop is written and nothing is left to name")

    let nowhere = store(nil, nil)
    try? fm.createSymbolicLink(atPath: nowhere.answeringURL.path, withDestinationPath: nowhere.directory.appendingPathComponent("gone.json").path)
    let nowhereKeeper = SettingsKeeper(store: nowhere)
    let nowhereOn = turnOnAnswering(nowhereKeeper, home: a, ticket: nowhereKeeper.stops.ticket)
    expect(nowhere.readAnsweringRecord() == nil && !nowhereKeeper.recordReadable && nowhereOn != nil && isLink(nowhere.answeringURL) && !nowhereKeeper.answers(home: a),
           "An answering record that is a link leading nowhere cannot be read: Turn on is refused, and the link is left as it is")

    let nowhereSettings = store(nil, AnsweringRecord())
    try? fm.createSymbolicLink(atPath: nowhereSettings.settingsURL.path, withDestinationPath: nowhereSettings.directory.appendingPathComponent("gone.json").path)
    let nowhereSettingsKeeper = SettingsKeeper(store: nowhereSettings)
    var nowhereLouder = nowhereSettingsKeeper.settings
    nowhereLouder.notices.sound = true
    nowhereSettingsKeeper.edit(nowhereLouder)
    let nowhereSaved = nowhereSettingsKeeper.save()
    expect(!nowhereSaved && isLink(nowhereSettings.settingsURL) && nowhereSettings.read().settings == nil && nowhereSettingsKeeper.problem != nil,
           "A settings.json that is a link leading nowhere cannot be read, and a save does not replace it")

    let throughLink = store(nil, AnsweringRecord())
    let realSettings = throughLink.directory.appendingPathComponent("real-settings.json")
    try? Data(#"{"notices":{"sound":true}}"#.utf8).write(to: realSettings)
    try? fm.createSymbolicLink(atPath: throughLink.settingsURL.path, withDestinationPath: realSettings.path)
    expect(SettingsKeeper(store: throughLink).settings.notices.sound, "A settings.json that is a link to a file is read through the link")

    let never = SettingsStore(directory: root.appendingPathComponent("never-made").appendingPathComponent("AgentNotch"))
    var neverFirst = false
    let neverKeeper = SettingsKeeper(store: never) { _, first in neverFirst = first }
    let neverSaved = neverKeeper.save(evenUnchanged: true)
    let neverOn = turnOnAnswering(neverKeeper, home: a, ticket: neverKeeper.stops.ticket)
    expect(neverFirst && neverKeeper.recordReadable && neverSaved && neverOn == nil && never.readAnsweringRecord() == record([a], false)
           && never.read().settings != nil && neverKeeper.problem == nil,
           "A first launch with no folder at all: defaults, a readable empty record, and the first save and Turn on make the folder and both files")

    // MARK: Quit names a window change the last read dropped

    let dropping = store("{}", AnsweringRecord())
    let droppingKeeper = SettingsKeeper(store: dropping)
    var droppingLouder = droppingKeeper.settings
    droppingLouder.notices.sound = true
    droppingKeeper.edit(droppingLouder)
    try? Data(#"{"notices":{"waiting":false}}"#.utf8).write(to: dropping.settingsURL)
    droppingKeeper.flush()
    let droppedQuit = droppingKeeper.unsavedChanges
    expect(droppedQuit == [otherLine] && !droppingKeeper.settings.notices.sound && dropping.read().settings?.notices.sound == false
           && dropping.read().settings?.notices.waiting == false,
           "A change made in Settings, then settings.json changed outside before the save, then quit: the file wins, and the quit question names the change dropped")
    droppingKeeper.flush()
    expect(droppingKeeper.unsavedChanges.isEmpty, "After Cancel, quitting again does not name the same drop a second time")

    let backAgain = store(#"{"notices":{"sound":true}}"#, AnsweringRecord())
    let backAgainKeeper = SettingsKeeper(store: backAgain)
    try? Data(#"{"notices":{"sound":false}}"#.utf8).write(to: backAgain.settingsURL)
    for sound in [false, true] {
        var next = backAgainKeeper.settings
        next.notices.sound = sound
        backAgainKeeper.edit(next)
    }
    backAgainKeeper.save()
    backAgainKeeper.flush()
    expect(backAgainKeeper.unsavedChanges == [otherLine] && backAgain.read().settings?.notices.sound == false,
           "settings.json changed outside, then a change in Settings flipped back to the copy last read, so a save finds nothing to write, then quit: the file wins, and the quit question names the change dropped")

    let unseen = store(#"{"notices":{"sound":true},"apps":{"endLingeringProcesses":false}}"#, AnsweringRecord())
    let unseenKeeper = SettingsKeeper(store: unseen)
    try? Data(#"{"apps":{"endLingeringProcesses":true}}"#.utf8).write(to: unseen.settingsURL)
    shut(unseen)
    // Reset turns the sound off, and turning it on again matches the copy last read.
    unseenKeeper.reset()
    var unseenLouder = unseenKeeper.settings
    unseenLouder.notices.sound = true
    unseenKeeper.edit(unseenLouder)
    unseenKeeper.flush()
    let unseenQuit = unseenKeeper.unsavedChanges
    unlock(unseen)
    expect(unseenQuit.contains("End Claude processes left behind by an editor: off") && unseenQuit.contains("Other changes made in Settings"),
           "With settings.json changed outside and then the folder closed, Reset and a change in Settings are named at quit, though they match the file as last read")

    let seen = store("{}", AnsweringRecord())
    let seenKeeper = SettingsKeeper(store: seen)
    var seenLouder = seenKeeper.settings
    seenLouder.notices.sound = true
    seenKeeper.edit(seenLouder)
    try? Data(#"{"notices":{"waiting":false}}"#.utf8).write(to: seen.settingsURL)
    seenKeeper.reload()
    let seenNotice = seenKeeper.notice
    seenKeeper.flush()
    expect(seenNotice != nil && seenKeeper.unsavedChanges.isEmpty, "A drop already shown in Settings before quitting is not named again at quit")

    let flippedBack = store(#"{"extras":{"outageBadges":true},"apps":{"endLingeringProcesses":true}}"#, AnsweringRecord())
    let flippedBytes = fm.contents(atPath: flippedBack.settingsURL.path) ?? Data()
    let flippedKeeper = SettingsKeeper(store: flippedBack)
    try? Data(#"{ "extras": "#.utf8).write(to: flippedBack.settingsURL)
    // Each switch flipped and flipped back. With the file unreadable every on is refused,
    // so the switch stays as the off left it, and keep-awake, off, never changes.
    var flippedRefusals = 0
    for path in [\AppSettings.extras.keepAwake, \AppSettings.extras.outageBadges, \AppSettings.apps.endLingeringProcesses] {
        for _ in 0..<2 {
            var next = flippedKeeper.settings
            next[keyPath: path].toggle()
            flippedKeeper.edit(next)
            if flippedKeeper.notice?.contains("could not be turned on: settings.json is there but cannot be read") == true { flippedRefusals += 1 }
        }
    }
    let flippedListRefusal = flippedKeeper.finished(.statusLine, .turnOn, login: .init(home: a), ticket: flippedKeeper.stops.ticket)
    flippedKeeper.finished(.statusLine, .turnOff, login: .init(home: a), ticket: flippedKeeper.stops.ticket)
    flippedKeeper.flush()
    let flippedQuit = flippedKeeper.unsavedChanges
    expect(flippedRefusals == 4 && flippedListRefusal != nil && !flippedQuit.contains { $0.hasPrefix("Keep the Mac awake") } && flippedQuit.contains("Show outages on the cards: off")
           && flippedQuit.contains("Claude status line for \(a): off") && !flippedQuit.contains { $0.hasPrefix("End Claude processes") }
           && !flippedKeeper.settings.extras.keepAwake && !flippedKeeper.settings.extras.outageBadges && !flippedKeeper.settings.apps.endLingeringProcesses,
           "With settings.json unreadable, keep-awake, outage, automatic ending and status line switches flipped on are refused: each stays as the last off left it, that off is named at quit, and automatic ending, which the record holds off, is not")
    try? flippedBytes.write(to: flippedBack.settingsURL)
    flippedKeeper.flush()
    expect(flippedKeeper.unsavedChanges.isEmpty, "Once settings.json reads again, as it was, those switches are no longer named")

    // MARK: Quit names every difference between Settings and what a restart reads

    func toggled(_ keeper: SettingsKeeper, _ path: WritableKeyPath<AppSettings, Bool>) {
        var next = keeper.settings
        next[keyPath: path].toggle()
        keeper.edit(next)
    }
    let awakeBack = store(#"{"extras":{"keepAwake":false}}"#, AnsweringRecord())
    let awakeKeeper = SettingsKeeper(store: awakeBack)
    try? Data(#"{"extras":{"keepAwake":true}}"#.utf8).write(to: awakeBack.settingsURL)
    toggled(awakeKeeper, \.extras.keepAwake)
    toggled(awakeKeeper, \.extras.keepAwake)
    let awakeSaved = awakeKeeper.save()
    let awakeShown = awakeKeeper.settings.extras.keepAwake
    awakeKeeper.flush()
    expect(awakeSaved && !awakeShown && awakeKeeper.unsavedChanges.isEmpty && !awakeKeeper.settings.extras.keepAwake && awakeBack.read().settings?.extras.keepAwake == false,
           "Keep-awake off, turned on outside, flipped on and back off in Settings, then quit: the on reads the file first and finds it on, so the off after it is saved, and nothing is named at quit")
    let awakeQuiet = store(#"{"extras":{"keepAwake":true}}"#, AnsweringRecord())
    let awakeQuietKeeper = SettingsKeeper(store: awakeQuiet)
    try? Data(#"{"extras":{"keepAwake":false}}"#.utf8).write(to: awakeQuiet.settingsURL)
    toggled(awakeQuietKeeper, \.extras.keepAwake)
    toggled(awakeQuietKeeper, \.extras.keepAwake)
    let awakeQuietSaved = awakeQuietKeeper.save()
    let awakeQuietShown = awakeQuietKeeper.settings.extras.keepAwake
    awakeQuietKeeper.flush()
    expect(awakeQuietSaved && awakeQuietShown && awakeQuietKeeper.unsavedChanges.isEmpty && awakeQuiet.read().settings?.extras.keepAwake == true,
           "Keep-awake on, turned off outside, flipped off and back on in Settings: the on reads the file, finds it off and writes it on at once")

    let outsideOnly = store(#"{"extras":{"keepAwake":false}}"#, AnsweringRecord())
    let outsideKeeper = SettingsKeeper(store: outsideOnly)
    try? Data(#"{"extras":{"keepAwake":true,"outageBadges":true},"notices":{"sound":true}}"#.utf8).write(to: outsideOnly.settingsURL)
    outsideKeeper.flush()
    expect(outsideKeeper.unsavedChanges.isEmpty && outsideKeeper.settings.extras.keepAwake,
           "With no change made in Settings, settings.json changed outside alone names nothing at quit")

    let failedSave = store(#"{"extras":{"keepAwake":false}}"#, AnsweringRecord())
    let failedKeeper = SettingsKeeper(store: failedSave)
    lock(failedSave)
    toggled(failedKeeper, \.extras.outageBadges)
    let failedNotice = failedKeeper.notice
    var failedLouder = failedKeeper.settings
    failedLouder.notices.sound = true
    failedKeeper.edit(failedLouder)
    failedKeeper.save()
    failedKeeper.flush()
    let failedQuit = failedKeeper.unsavedChanges
    unlock(failedSave)
    expect(failedQuit == [otherLine] && !failedKeeper.settings.extras.outageBadges && failedNotice?.hasPrefix("Outage badges could not be turned on: settings.json could not be written") == true,
           "A switch turned on while settings.json cannot be written is refused at once and not named at quit; another change that could not be saved is")

    let keptFlip = store(#"{"extras":{"keepAwake":true}}"#, AnsweringRecord())
    let keptKeeper = SettingsKeeper(store: keptFlip)
    toggled(keptKeeper, \.extras.keepAwake)
    try? Data(#"{"extras":{"keepAwake":true},"notch":{"width":90}}"#.utf8).write(to: keptFlip.settingsURL)
    keptKeeper.reload()
    lock(keptFlip)
    keptKeeper.flush()
    let keptQuit = keptKeeper.unsavedChanges
    unlock(keptFlip)
    expect(!keptKeeper.settings.extras.keepAwake && keptQuit == ["Keep the Mac awake while a session is working: off"],
           "A switch turned off here and not saved, a reload that takes in a change made outside, then quit with nothing writable: the off is still named")

    let droppedOn = store(#"{"extras":{"keepAwake":false}}"#, AnsweringRecord())
    let droppedOnKeeper = SettingsKeeper(store: droppedOn)
    lock(droppedOn)
    toggled(droppedOnKeeper, \.extras.keepAwake)
    droppedOnKeeper.save()
    unlock(droppedOn)
    try? Data(#"{"extras":{"keepAwake":false},"notch":{"width":90}}"#.utf8).write(to: droppedOn.settingsURL)
    droppedOnKeeper.reload()
    droppedOnKeeper.save()
    droppedOnKeeper.flush()
    expect(!droppedOnKeeper.settings.extras.keepAwake && droppedOn.read().settings?.extras.keepAwake == false && droppedOnKeeper.notice?.hasPrefix("Keep-awake could not be turned on") == true
           && droppedOnKeeper.unsavedChanges.isEmpty,
           "A switch turned on here that could not be saved, then settings.json changed outside and read again: refused at once, never put back or saved, and Settings says why")


    // MARK: Change detection sees access and identity

    let stamped = store(nil, record([a], false))
    let fixedTime = Date(timeIntervalSince1970: 1_800_000_000)
    try? fm.setAttributes([.modificationDate: fixedTime, .posixPermissions: 0o644], ofItemAtPath: stamped.answeringURL.path)
    let stampBefore = stamped.stamp()
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stamped.answeringURL.path)
    let stampAccess = stamped.stamp()
    let twin = stamped.directory.appendingPathComponent("twin.json")
    try? fm.contents(atPath: stamped.answeringURL.path)?.write(to: twin)
    try? fm.setAttributes([.modificationDate: fixedTime, .posixPermissions: 0o600], ofItemAtPath: twin.path)
    rename(twin.path, stamped.answeringURL.path)
    let stampTwin = stamped.stamp()
    shut(stamped)
    let stampClosed = stamped.stamp()
    unlock(stamped)
    expect(stampBefore != stampAccess, "Changing only who may read the record changes the stamp, so the app reads it again")
    expect(stampAccess != stampTwin, "Another file of the same size and time put in the record's place changes the stamp")
    expect(stampTwin != stampClosed, "Closing the folder to search changes the stamp")
    let linkStamped = store(nil, nil)
    let stampMissing = linkStamped.stamp()
    try? fm.createSymbolicLink(atPath: linkStamped.answeringURL.path, withDestinationPath: linkStamped.directory.appendingPathComponent("gone.json").path)
    expect(stampMissing != linkStamped.stamp(), "A missing record that becomes a link leading nowhere changes the stamp")

    // MARK: Turning automatic ending on writes the record's off away at once, or is refused

    let veto = store(#"{"apps":{"endLingeringProcesses":true}}"#, record([], true))
    let vetoBytes = fm.contents(atPath: veto.answeringURL.path)
    let vetoKeeper = SettingsKeeper(store: veto)
    lock(veto)
    var vetoOn = vetoKeeper.settings
    vetoOn.apps.endLingeringProcesses = true
    vetoKeeper.edit(vetoOn)
    let vetoShown = vetoKeeper.settings.apps.endLingeringProcesses
    let vetoNotice = vetoKeeper.notice
    let vetoRuns = vetoKeeper.endsLingeringProcesses
    vetoKeeper.flush()
    let vetoQuit = vetoKeeper.unsavedChanges
    unlock(veto)
    vetoKeeper.flush()
    expect(!vetoShown && !vetoRuns && vetoNotice?.hasPrefix("Automatic ending could not be turned on: the answering record could not be written") == true && vetoQuit.isEmpty
           && fm.contents(atPath: veto.answeringURL.path) == vetoBytes && !vetoKeeper.endsLingeringProcesses && vetoKeeper.unsavedChanges.isEmpty,
           "Automatic ending turned on in Settings while the record, readable, says off and cannot be written: refused, the switch goes back off, it does not run, Settings says why, and nothing waits to be written later")

    // MARK: A record written by someone else between the app's read and its write

    let stale = store(nil, record([a], false))
    let staleRevision = stale.readAnsweringRecordRevision().revision
    let staleOther = (try? record([a, b], false).encoded()) ?? Data()
    handEdit(stale, staleOther)
    let staleThrew = (try? stale.writeAnsweringRecord(AnsweringRecord(), over: staleRevision)) == nil
    expect(staleThrew && fm.contents(atPath: stale.answeringURL.path) == staleOther,
           "The record is written only over the record as read: one changed since is left as it is")

    let sentinel = "/agentnotch-written-meanwhile"
    var withSentinel = record([a, b], false)
    withSentinel.insertPath(sentinel)
    let sentinelBytes = (try? withSentinel.encoded()) ?? Data()
    for (name, written) in [("a record", sentinelBytes), ("something that is not a record", junk)] {
        let meanwhile = Meanwhile()
        var overlapped = store(nil, record([a, b], false))
        meanwhile.url = overlapped.answeringURL
        overlapped.beforeAnsweringWrite = { meanwhile.run() }
        let overlapKeeper = SettingsKeeper(store: overlapped)
        meanwhile.changes = [{ _ in written }]
        let outcome = overlapKeeper.stopAnswering(home: a)
        if written == junk {
            expect(meanwhile.fired == 1 && outcome != nil && fm.contents(atPath: overlapped.answeringURL.path) == junk && overlapKeeper.answering.isEmpty
                   && overlapKeeper.unsavedChanges == [stopLine(a)],
                   "\(name.prefix(1).uppercased() + name.dropFirst()) written between the app's read and its write is left alone: nothing answered, and the stop waits and is named")
        } else {
            expect(meanwhile.fired == 1 && outcome == nil && overlapped.readAnsweringRecord()?.folders == [Bridge.loginFolder(b), sentinel]
                   && !overlapKeeper.answers(home: a) && overlapKeeper.answers(home: b),
                   "A record written between the app's read and its write is read again, and the stop is made over it, keeping its new entry")
        }
    }
    let closing = Meanwhile()
    var closingStore = store(nil, record([a, b], false))
    let closingBytes = fm.contents(atPath: closingStore.answeringURL.path)
    closing.url = closingStore.answeringURL
    closingStore.beforeAnsweringWrite = { closing.run() }
    let closingKeeper = SettingsKeeper(store: closingStore)
    let closingURL = closingStore.answeringURL
    // The other writer only takes away read access; writing its bytes back then fails.
    closing.changes = [{ found in
        try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closingURL.path)
        return found ?? Data()
    }]
    let closingOutcome = closingKeeper.stopAnswering(home: a)
    try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: closingStore.answeringURL.path)
    expect(closingOutcome != nil && fm.contents(atPath: closingStore.answeringURL.path) == closingBytes && closingKeeper.unsavedChanges == [stopLine(a)],
           "A record that can no longer be read by the time of the write is left as it is, and the stop waits and is named")

    let busy = Meanwhile()
    var busyStore = store(nil, record([a, b], false))
    busy.url = busyStore.answeringURL
    busyStore.beforeAnsweringWrite = { busy.run() }
    let busyKeeper = SettingsKeeper(store: busyStore)
    busy.changes = (1...5).map { round in
        var next = record([a, b], false)
        next.insertPath("\(sentinel)-\(round)")
        let bytes = (try? next.encoded()) ?? Data()
        return { _ in bytes }
    }
    let busyOutcome = busyKeeper.stopAnswering(home: a)
    expect(busyOutcome != nil && busy.fired == 3 && busyStore.readAnsweringRecord()?.folders.contains("\(sentinel)-3") == true && !busyKeeper.answers(home: a)
           && busyKeeper.unsavedChanges == [stopLine(a)],
           "A record that keeps changing between each read and write is tried a few times, then left as the other writer left it, the stop waiting")

    // MARK: Turning automatic ending on, over the record as it is on disk then

    let offWithA = (try? record([a], true).encoded()) ?? Data()
    func turnEndingOn(_ keeper: SettingsKeeper) {
        var next = keeper.settings
        next.apps.endLingeringProcesses = true
        keeper.edit(next)
    }
    // The review's sequence: the record says off; turned on while the folder cannot be
    // written; the record made unreadable and seen by a use, not a reload; repaired to
    // the same bytes; write access back.
    let repairedOff = store(#"{"apps":{"endLingeringProcesses":false}}"#, record([], true))
    let repairedBytes = fm.contents(atPath: repairedOff.answeringURL.path) ?? Data()
    let repairedKeeper = SettingsKeeper(store: repairedOff)
    lock(repairedOff)
    turnEndingOn(repairedKeeper)
    let repairedShown = repairedKeeper.settings.apps.endLingeringProcesses
    unlock(repairedOff)
    handEdit(repairedOff, junk)
    let repairedUse = repairedKeeper.endsLingeringProcesses || !repairedKeeper.answeringNow.isEmpty
    handEdit(repairedOff, repairedBytes)
    repairedKeeper.save()
    repairedKeeper.reloadRecord()
    repairedKeeper.reload()
    repairedKeeper.flush()
    expect(!repairedShown && !repairedUse && !repairedKeeper.endsLingeringProcesses && !repairedKeeper.settings.apps.endLingeringProcesses
           && fm.contents(atPath: repairedOff.answeringURL.path) == repairedBytes && endingInFile(repairedOff) == false && repairedKeeper.unsavedChanges.isEmpty,
           "The record says off, automatic ending turned on while the folder cannot be written, the record made unreadable and seen by a use, repaired to the same bytes, write access back: it does not run and the switch shows off")

    let plainOn = store(#"{"apps":{"endLingeringProcesses":false}}"#, record([a], true))
    let plainKeeper = SettingsKeeper(store: plainOn)
    turnEndingOn(plainKeeper)
    let plainAtOnce = (shown: plainKeeper.settings.apps.endLingeringProcesses, record: plainOn.readAnsweringRecord())
    plainKeeper.save()
    expect(plainAtOnce.shown && plainAtOnce.record == record([a], false) && plainKeeper.endsLingeringProcesses && plainKeeper.notice == nil,
           "Automatic ending turned on in Settings with the record saying off and writable: the off is written away at once, the record's entries kept, and it runs once the setting is saved")

    let unseenOff = store(#"{"apps":{"endLingeringProcesses":false}}"#, record([], true))
    let unseenOffKeeper = SettingsKeeper(store: unseenOff)
    handEdit(unseenOff, offWithA)
    turnEndingOn(unseenOffKeeper)
    unseenOffKeeper.save()
    expect(unseenOff.readAnsweringRecord() == record([a], false) && unseenOffKeeper.settings.apps.endLingeringProcesses && unseenOffKeeper.endsLingeringProcesses,
           "Automatic ending turned on in Settings after the record was changed by hand and before the app read it again: the on is the later word, written over the record as it is on disk, its new entry kept")

    let racingOn = Meanwhile()
    var racingStore = store(#"{"apps":{"endLingeringProcesses":false}}"#, record([], true))
    racingOn.url = racingStore.answeringURL
    racingStore.beforeAnsweringWrite = { racingOn.run() }
    let racingKeeper = SettingsKeeper(store: racingStore)
    racingOn.changes = [{ _ in offWithA }]
    turnEndingOn(racingKeeper)
    expect(racingOn.fired == 1 && racingStore.readAnsweringRecord() == record([a], false) && racingKeeper.settings.apps.endLingeringProcesses,
           "Automatic ending turned on in Settings, and the record written by someone else between the app's read and its write: read again, and the off written away over it, its entry kept")

    let twice = store(#"{"apps":{"endLingeringProcesses":true}}"#, record([], false))
    let twiceKeeper = SettingsKeeper(store: twice)
    var twiceOff = twiceKeeper.settings
    twiceOff.apps.endLingeringProcesses = false
    twiceKeeper.edit(twiceOff)
    turnEndingOn(twiceKeeper)
    twiceKeeper.save()
    expect(twiceKeeper.endsLingeringProcesses && twice.readAnsweringRecord()?.endingOff == false && twiceKeeper.unsavedChanges.isEmpty,
           "Automatic ending turned off and on again in Settings runs once saved: the on writes away the off just written")

    // MARK: Automatic ending runs only when every place says on, read right then

    let everyPlace = store(#"{"apps":{"endLingeringProcesses":true}}"#, record([], false))
    let everyKeeper = SettingsKeeper(store: everyPlace)
    let everyBefore = everyKeeper.endsLingeringProcesses
    try? Data(#"{"apps":{"endLingeringProcesses":false}}"#.utf8).write(to: everyPlace.settingsURL)
    let everyHandOff = everyKeeper.endsLingeringProcesses
    try? Data(#"{ "apps": "#.utf8).write(to: everyPlace.settingsURL)
    let everyUnreadable = everyKeeper.endsLingeringProcesses
    try? Data(#"{"apps":{"endLingeringProcesses":true}}"#.utf8).write(to: everyPlace.settingsURL)
    try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: everyPlace.settingsURL.path)
    let everyClosed = everyKeeper.endsLingeringProcesses
    try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: everyPlace.settingsURL.path)
    expect(everyBefore && !everyHandOff && !everyUnreadable && !everyClosed && everyKeeper.endsLingeringProcesses,
           "On in Settings, on in settings.json and the record fine: it runs. settings.json changed by hand to off, with no timer and no reload: the very next use says no; settings.json half written or closed: no")

    let flipStore = store(#"{"apps":{"endLingeringProcesses":false}}"#, record([], false))
    let flipKeeperOn = SettingsKeeper(store: flipStore)
    turnEndingOn(flipKeeperOn)
    let flipAtOnce = (file: endingInFile(flipStore), runs: flipKeeperOn.endsLingeringProcesses, needsSave: flipKeeperOn.needsSave)
    expect(flipAtOnce.file == true && flipAtOnce.runs && !flipAtOnce.needsSave,
           "Turned on in Settings with both files healthy: on in settings.json before the edit returns, and it runs at once")
    let flipOffStore = store(#"{"apps":{"endLingeringProcesses":true}}"#, record([], false))
    let flipOffKeeper = SettingsKeeper(store: flipOffStore)
    let flipOffBefore = flipOffKeeper.endsLingeringProcesses
    lock(flipOffStore)
    var flipOff = flipOffKeeper.settings
    flipOff.apps.endLingeringProcesses = false
    flipOffKeeper.edit(flipOff)
    let flipOffNow = flipOffKeeper.endsLingeringProcesses
    unlock(flipOffStore)
    expect(flipOffBefore && !flipOffNow, "Turned off in Settings with neither file writable yet, it stops at once")
    let laterOn = store(#"{"apps":{"endLingeringProcesses":true}}"#, record([], false))
    let laterKeeper = SettingsKeeper(store: laterOn)
    var laterOff = laterKeeper.settings
    laterOff.apps.endLingeringProcesses = false
    laterKeeper.edit(laterOff)
    let laterWritten = laterOn.readAnsweringRecord()?.endingOff == true
    if let notOff = try? record([], false).encoded() { handEdit(laterOn, notOff) }
    expect(laterWritten && laterOn.read().settings?.apps.endLingeringProcesses == true && !laterKeeper.endsLingeringProcesses,
           "Turned off in Settings and written to the record, then the record edited back to not off by hand before settings.json is saved: Settings still says off, so it does not run")

    let pure = store(#"{"apps":{"endLingeringProcesses":true},"extras":{"keepAwake":true}}"#, record([], false))
    let pureKeeper = SettingsKeeper(store: pure)
    var pureLouder = pureKeeper.settings
    pureLouder.notices.sound = true
    pureKeeper.edit(pureLouder)
    var pureAway = pureKeeper.settings
    pureAway.extras.keepAwake = false
    pureKeeper.edit(pureAway)
    try? Data(#"{"apps":{"endLingeringProcesses":false},"extras":{"keepAwake":true},"notch":{"width":90}}"#.utf8).write(to: pure.settingsURL)
    let pureBefore = (settings: pureKeeper.settings, needsSave: pureKeeper.needsSave, problem: pureKeeper.problem, notice: pureKeeper.notice)
    let pureRuns = pureKeeper.endsLingeringProcesses
    let pureAfter = (settings: pureKeeper.settings, needsSave: pureKeeper.needsSave, problem: pureKeeper.problem, notice: pureKeeper.notice)
    pureKeeper.save()
    expect(!pureRuns && pureAfter.settings == pureBefore.settings && pureAfter.needsSave && pureBefore.needsSave && pureAfter.problem == pureBefore.problem && pureAfter.notice == nil
           && pureKeeper.notice != nil && pure.read().settings?.extras.keepAwake == false && pure.read().settings?.notch.width == 90 && pure.read().settings?.notices.sound == false,
           "Asking whether automatic ending runs only reads: the settings, what waits to be saved and the notice are as before, and the next save still finds settings.json changed outside, keeps the off flipped here and drops the other change with a word")

    // MARK: Nothing acts on an old copy of the record

    let contested = Meanwhile()
    var contestedStore = store(#"{"apps":{"endLingeringProcesses":true}}"#, record([a, b], false))
    contested.url = contestedStore.answeringURL
    contestedStore.beforeAnsweringWrite = { contested.run() }
    let contestedKeeper = SettingsKeeper(store: contestedStore)
    let contestedBefore = contestedKeeper.answers(home: b) && contestedKeeper.endsLingeringProcesses
    contested.changes = (1...5).map { round in
        var next = record([a], true)
        next.insertPath("\(sentinel)-\(round)")
        let bytes = (try? next.encoded()) ?? Data()
        return { _ in bytes }
    }
    let contestedOutcome = contestedKeeper.stopAnswering(home: a)
    expect(contestedBefore && contestedOutcome != nil && contested.fired == 3 && !contestedKeeper.answers(home: a) && !contestedKeeper.answers(home: b)
           && !contestedKeeper.endsLingeringProcesses,
           "With A and B answered and automatic ending running, A stopped while another writer takes B out and sets automatic ending off on each of the three tries: B is not answered and automatic ending does not run")
    expect(!AnsweringRecord.lists(contestedKeeper.answering, home: b) && !contestedKeeper.settings.apps.endLingeringProcesses
           && contestedKeeper.unsavedChanges.contains(stopLine(a)) && contestedStore.readAnsweringRecord()?.folders.contains("\(sentinel)-3") == true,
           "After those three tries Settings shows the record as the other writer left it, B out and automatic ending off, the stop of A still waiting and the other writer's record not written over")
    let settled = Meanwhile()
    var settledStore = store(nil, record([a, b], false))
    settled.url = settledStore.answeringURL
    settledStore.beforeAnsweringWrite = { settled.run() }
    let settledKeeper = SettingsKeeper(store: settledStore)
    lock(settledStore)
    settledKeeper.stopAnswering(home: a)
    unlock(settledStore)
    let settledWaiting = settledKeeper.unsavedChanges == [stopLine(a)]
    settled.changes = (1...5).map { round in
        var next = record([b], false)
        next.insertPath("\(sentinel)-\(round)")
        let bytes = (try? next.encoded()) ?? Data()
        return { _ in bytes }
    }
    let settledOn = turnOnAnswering(settledKeeper, home: root.path, ticket: settledKeeper.stops.ticket)
    expect(settledWaiting && settled.fired == 3 && settledOn != nil && settledKeeper.unsavedChanges.isEmpty && settledKeeper.answers(home: b) && !settledKeeper.answers(home: a),
           "A stop the other writer's record already holds is done once the three tries end: it is no longer named at quit")

    let flicker = store(#"{"apps":{"endLingeringProcesses":true}}"#, record([a], false))
    let flickerKeeper = SettingsKeeper(store: flicker)
    // The app's timer: both files read again when the stamp moved, the record alone otherwise.
    var flickerStamp = flicker.stamp()
    func flickerTick() {
        let now = flicker.stamp()
        guard now != flickerStamp else { return flickerKeeper.reloadRecord() }
        flickerStamp = now
        flickerKeeper.reload()
    }
    shut(flicker)
    flickerTick()
    unlock(flicker)
    let flickerStarted = flickerKeeper.startNewRecord()
    shut(flicker)
    let flickerUse = (answers: flickerKeeper.answers(home: a), ends: flickerKeeper.endsLingeringProcesses)
    flickerTick()
    let flickerShown = (answering: flickerKeeper.answering, readable: flickerKeeper.recordReadable, ends: flickerKeeper.endsLingeringProcesses)
    unlock(flicker)
    expect(flickerStarted == nil && !flickerUse.answers && !flickerUse.ends,
           "The timer sees the folder closed, access comes back, Start a new record finds the record reads again, the folder is closed again before the next tick: nothing is answered and nothing is ended")
    expect(flickerShown.answering.isEmpty && !flickerShown.readable && !flickerShown.ends,
           "At the next tick, with the stamp as the timer last saw it, the record is read anyway, so Settings shows it cannot be read")

    // MARK: settings.json that cannot be read at launch

    let halfAtLaunch = store(#"{ "notices": "#, AnsweringRecord())
    let halfKeeper = SettingsKeeper(store: halfAtLaunch)
    expect(halfKeeper.problem?.contains("settings.json is there but cannot be read") == true,
           "A settings.json that cannot be read at launch is named in Settings from the start")
    halfKeeper.save()
    expect(halfKeeper.problem?.contains("settings.json is there but cannot be read") == true,
           "A save with nothing to write keeps the warning while settings.json still cannot be read")

    // MARK: Files larger than any real one

    let oversized = store(nil, nil)
    let padding = String(repeating: " ", count: SettingsStore.largestFile)
    let recordText = (try? record([a], false).encoded()).map { String(decoding: $0, as: UTF8.self) } ?? ""
    try? Data((#"{"notices":{"sound":true}}"# + padding).utf8).write(to: oversized.settingsURL)
    try? Data((recordText + padding).utf8).write(to: oversized.answeringURL)
    let oversizedKeeper = SettingsKeeper(store: oversized)
    var oversizedEdit = oversizedKeeper.settings
    oversizedEdit.notch.width = 90
    oversizedKeeper.edit(oversizedEdit)
    let oversizedSaved = oversizedKeeper.save()
    let sizes = [oversized.settingsURL, oversized.answeringURL].map { (try? fm.attributesOfItem(atPath: $0.path))?[.size] as? Int }
    expect(oversized.read().settings == nil && oversized.readAnsweringRecord() == nil && !oversizedKeeper.settings.notices.sound && !oversizedKeeper.answers(home: a)
           && !oversizedKeeper.recordReadable && oversizedKeeper.problem != nil && !oversizedSaved && sizes.allSatisfy { ($0 ?? 0) > SettingsStore.largestFile },
           "settings.json and answering.json larger than 4 MB cannot be read: nothing answered, the settings not taken, Settings says so, and a save leaves the file as it is")

    // MARK: Saving through a link

    let dotfiles = store(nil, nil)
    let realSettingsFile = dotfiles.directory.appendingPathComponent("dotfiles-settings.json")
    let realRecordFile = dotfiles.directory.appendingPathComponent("dotfiles-answering.json")
    try? Data("{}".utf8).write(to: realSettingsFile)
    try? record([a, b], false).encoded().write(to: realRecordFile)
    try? fm.createSymbolicLink(atPath: dotfiles.settingsURL.path, withDestinationPath: realSettingsFile.path)
    try? fm.createSymbolicLink(atPath: dotfiles.answeringURL.path, withDestinationPath: realRecordFile.path)
    let dotfilesKeeper = SettingsKeeper(store: dotfiles)
    var dotfilesLouder = dotfilesKeeper.settings
    dotfilesLouder.notices.sound = true
    dotfilesKeeper.edit(dotfilesLouder)
    let dotfilesSaved = dotfilesKeeper.save()
    let dotfilesStopped = dotfilesKeeper.stopAnswering(home: a)
    let realSettingsRead = fm.contents(atPath: realSettingsFile.path).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
    let realRecordRead = fm.contents(atPath: realRecordFile.path).flatMap(AnsweringRecord.decode)
    expect(dotfilesSaved && isLink(dotfiles.settingsURL) && realSettingsRead?.notices.sound == true,
           "A settings.json that is a link to a file is saved through the link: the link stays a link, and the file it leads to has the change")
    expect(dotfilesStopped == nil && isLink(dotfiles.answeringURL) && realRecordRead == record([b], false),
           "An answering.json that is a link to a file is written through the link: the link stays a link, and the file it leads to has the stop")

    // MARK: Turn on grants the folder the sheet showed

    let sheetRoot = root.appendingPathComponent("sheet")
    let sheetA = sheetRoot.appendingPathComponent("A").path, sheetB = sheetRoot.appendingPathComponent("B").path
    let sheetC = sheetRoot.appendingPathComponent("C").path
    let sheetLink = sheetRoot.appendingPathComponent("L").path
    for folder in [sheetA, sheetB, sheetC] { try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true) }
    func pointSheetLink(to target: String) {
        try? fm.removeItem(atPath: sheetLink)
        try? fm.createSymbolicLink(atPath: sheetLink, withDestinationPath: target)
    }
    let claude = ClaudeIntegration.Version(2, 1, 284)
    func claudeSettings(_ folder: String) -> Data? { fm.contents(atPath: ClaudeIntegration.settingsURL(home: URL(fileURLWithPath: folder)).path) }
    // B and C have the answering entry in their settings.json, and the record lists neither.
    for folder in [sheetB, sheetC] {
        if let plan = try? ClaudeIntegration.installPlan(.answering, home: URL(fileURLWithPath: folder), bridge: answeringHelper, version: claude) { _ = try? ClaudeIntegration.apply(plan) }
    }
    // The app's Turn on and Turn off: the login taken at the click, `meanwhile` run while
    // the version is asked for, then the plan. A plan that needs confirmation goes to the
    // sheet, `whileOpen` runs, and the owner confirms; one that does not is done at once.
    // `sheet` is the preview the owner saw, also when the confirm was then refused.
    func press(_ action: ClaudeIntegration.Installed.Action, _ home: String, keeper: SettingsKeeper, meanwhile: () -> Void = {}, whileOpen: () -> Void = {})
        -> (refusal: ClaudeIntegration.Refusal?, outcome: String?, sheet: String?) {
        let clicked = ClaudeIntegration.Login(home: home)
        meanwhile()
        var shown: String?
        do {
            let plan = action == .turnOff
                ? try ClaudeIntegration.uninstallPlan(.answering, login: clicked)
                : try ClaudeIntegration.installPlan(.answering, login: clicked, bridge: answeringHelper, version: claude, action: action)
            guard plan.needsConfirmation else { return (nil, keeper.finished(.answering, action, login: plan.login, ticket: keeper.stops.ticket), nil) }
            shown = plan.preview
            whileOpen()
            return (nil, keeper.finished(try ClaudeIntegration.apply(plan), ticket: keeper.stops.ticket), plan.preview)
        } catch {
            return (error as? ClaudeIntegration.Refusal, nil, shown)
        }
    }
    let sheetStore = store(nil, AnsweringRecord())
    let sheetKeeper = SettingsKeeper(store: sheetStore)
    var sheetBefore: (a: Data?, b: Data?, record: Data?) { (claudeSettings(sheetA), claudeSettings(sheetB), fm.contents(atPath: sheetStore.answeringURL.path)) }

    pointSheetLink(to: sheetA)
    let waitBefore = sheetBefore
    let waited = press(.turnOn, sheetLink, keeper: sheetKeeper, meanwhile: { pointSheetLink(to: sheetB) })
    let waitAfter = sheetBefore
    expect(waitBefore.b != nil && waited.refusal == .loginChanged && waited.sheet == nil && waitAfter.a == waitBefore.a && waitAfter.b == waitBefore.b && waitAfter.record == waitBefore.record
           && !sheetKeeper.answers(home: sheetB) && !sheetKeeper.answers(home: sheetA),
           "Turn on pressed through a link to A, the link pointed at B, which has the entry and is not answered, while the version is asked for: refused before any sheet, the record as it was, B not answered, and neither settings.json changed")

    let alreadyPlan = try? ClaudeIntegration.installPlan(.answering, login: .init(home: sheetC), bridge: answeringHelper, version: claude)
    let alreadyRecord = fm.contents(atPath: sheetStore.answeringURL.path)
    let alreadyNoSheet = alreadyPlan.map { sheetKeeper.finished(.answering, .turnOn, login: $0.login, ticket: sheetKeeper.stops.ticket) }
    let alreadyHeld = (record: fm.contents(atPath: sheetStore.answeringURL.path), answers: sheetKeeper.answers(home: sheetC))
    expect(alreadyPlan?.changesNothing == true && alreadyPlan?.needsConfirmation == true && alreadyPlan?.preview.contains(Bridge.loginFolder(sheetC)) == true
           && alreadyNoSheet != nil && alreadyNoSheet != .some(nil) && alreadyHeld.record == alreadyRecord && !alreadyHeld.answers,
           "Turn on for a login whose settings.json already has the entry changes nothing in the file, but still needs the sheet, which names the folder, and nothing is granted without it")
    let alreadyConfirmed = alreadyPlan.map { plan in (try? ClaudeIntegration.apply(plan)).map { sheetKeeper.finished($0, ticket: sheetKeeper.stops.ticket) } }
    expect(alreadyConfirmed == .some(.some(nil)) && sheetKeeper.answers(home: sheetC) && claudeSettings(sheetC) != nil,
           "Once that sheet is confirmed, the app answers for the folder it named")

    pointSheetLink(to: sheetA)
    let openBefore = sheetBefore
    let opened = press(.turnOn, sheetLink, keeper: sheetKeeper, whileOpen: { pointSheetLink(to: sheetB) })
    let openAfter = sheetBefore
    let changedLine = ClaudeIntegration.Refusal.loginChanged.description
    expect(opened.refusal == .loginChanged && changedLine.hasPrefix("This login folder changed") && openAfter.a == openBefore.a && openAfter.b == openBefore.b && openAfter.record == openBefore.record
           && !sheetKeeper.answers(home: sheetB) && !sheetKeeper.answers(home: sheetA),
           "Turn on previewed through a link to A, the link then pointed at B, which has the entry and is not answered: confirming writes neither settings.json, leaves the record as it was, and says the login folder changed")
    pointSheetLink(to: sheetA)
    let plain = press(.turnOn, sheetLink, keeper: sheetKeeper)
    expect(plain.refusal == nil && plain.outcome == nil && plain.sheet?.contains(Bridge.loginFolder(sheetA)) == true && ClaudeIntegration.installed(home: URL(fileURLWithPath: sheetA)).answering
           && sheetStore.readAnsweringRecord()?.folders == [Bridge.loginFolder(sheetA), Bridge.loginFolder(sheetC)] && sheetKeeper.answers(home: sheetLink) && !sheetKeeper.answers(home: sheetB),
           "Turn on through a link that stays put shows the folder it leads to, writes it and answers for that folder only")
    let bOn = press(.turnOn, sheetB, keeper: sheetKeeper).outcome == nil && sheetKeeper.answers(home: sheetB)
    let offBefore = (a: claudeSettings(sheetA), b: claudeSettings(sheetB))
    let off = press(.turnOff, sheetLink, keeper: sheetKeeper, whileOpen: { pointSheetLink(to: sheetB) })
    expect(bOn && off.refusal == .loginChanged && claudeSettings(sheetA) == offBefore.a && claudeSettings(sheetB) == offBefore.b && sheetKeeper.answers(home: sheetB),
           "Turn off previewed through a link to A, the link then pointed at B: neither settings.json is changed, and B, which the sheet never showed, is not stopped")
    let swapped = sheetRoot.appendingPathComponent("S").path, swappedAside = sheetRoot.appendingPathComponent("S-old").path
    try? fm.createDirectory(atPath: swapped, withIntermediateDirectories: true)
    let swap = press(.turnOn, swapped, keeper: sheetKeeper, whileOpen: {
        try? fm.moveItem(atPath: swapped, toPath: swappedAside)
        try? fm.createDirectory(atPath: swapped, withIntermediateDirectories: true)
    })
    expect(swap.refusal == .loginChanged && claudeSettings(swapped) == nil && claudeSettings(swappedAside) == nil && !sheetKeeper.answers(home: swapped),
           "A login folder replaced by another folder at the same path while the sheet is open: refused, with nothing written and nothing answered")

    let lateStore = store(nil, AnsweringRecord())
    let lateKeeper = SettingsKeeper(store: lateStore)
    try? fm.removeItem(atPath: ClaudeIntegration.settingsURL(home: URL(fileURLWithPath: sheetA)).path)
    pointSheetLink(to: sheetA)
    let latePlan = try? ClaudeIntegration.installPlan(.answering, login: .init(home: sheetLink), bridge: answeringHelper, version: claude)
    let lateApplied = latePlan.flatMap { try? ClaudeIntegration.apply($0) }
    pointSheetLink(to: sheetB)
    let lateOutcome = lateApplied.map { lateKeeper.finished($0, ticket: lateKeeper.stops.ticket) }
    expect(lateApplied?.wrote == true && lateOutcome??.contains("was written to settings.json in \(Bridge.loginFolder(sheetA))") == true && lateOutcome??.contains("does not answer") == true
           && lateStore.readAnsweringRecord() == AnsweringRecord() && !lateKeeper.answers(home: sheetA) && !lateKeeper.answers(home: sheetB),
           "The link pointed elsewhere after the change to settings.json was made, before the app's side: nothing is answered, and the message says the entry was written and the app does not answer for it")
}

/// Random sequences of what the owner, the disk and the app can do, from a fixed seed.
/// After every step: the app answers for a login only if that login's latest grant (a
/// finished Turn on, or a hand edit of the record listing it) came after its latest
/// stop (Stop answering, Reset, a Start a new record that replaced the file, or a hand
/// edit of the record leaving it out, once the app's timer has read it); automatic
/// ending likewise, a new off written in the record by hand stopping it, an on waiting
/// from Settings included; Repair and Turn on never touch a record that cannot be read; a
/// record another writer changed between the app's read and its write is not written
/// over unread; and at every relaunch, a login answered for, automatic ending on, or a
/// change made in Settings lost, against the owner's latest choice, was named by the
/// quit question first, and every switch Settings showed otherwise than the file a
/// restart reads, once the owner changed something there. Logins are also reached
/// through a link that is pointed at another login or taken away, and the app's folder
/// is locked, closed to search and opened again. A login folder is moved aside and
/// another one put at its path, which ends its grant. Two sequences from the reviews
/// run as steps of their own: automatic ending turned on and not saved, then an off in
/// the record, the record moved aside and settings.json changed outside; and a status
/// line or events Turn off through the link that waits, the link pointed at another
/// login before the retry. A third: a switch turned on and not saved, then settings.json
/// written out again with the same settings. An on the app writes into settings.json
/// counts as the owner's only when nothing outside changed the file since the flip.
/// A login folder is moved away, stopped at its new path and moved back, which ends
/// its grant.
/// After every step the app's own uses (`answeringNow`, `endsLingeringProcesses`) are
/// asked, and must change nothing.
@MainActor private func runAnsweringSequenceChecks(logins: [String], root: URL) {
    let fm = FileManager.default
    try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    var random = SeededRandom(seed: 0xA25E_2026)
    let sequences = 3_000, steps = 16
    let junk = Data("{\"version\":1".utf8)
    let sentinel = "/agentnotch-written-meanwhile"
    var failures: [String: String] = [:]
    var relaunches = 0, unreadableSteps = 0, lockedSteps = 0, closedSteps = 0, warnedRelaunches = 0
    var movedWhileWaiting = 0, droppedNamed = 0, overlaps = 0, newRecords = 0, handRemovals = 0, refusedOns = 0, untimedUses = 0, everyTryWins = 0
    var handOffs = 0, switchesNamed = 0, replacedFolders = 0, endingSequences = 0, relinkedWaits = 0, lockedOnsRefused = 0, roundTrips = 0, onsChecked = 0
    var listActions = 0, listOnsDone = 0, listRefused = 0, intakeTaken = 0
    let endingRule = "Automatic ending turned on while settings.json cannot be written, then an off in the record, the record moved aside and settings.json changed outside saying off: automatic ending stays off and does not run"
    let onRule = "A switch is on in Settings only while settings.json, as the app last read or wrote it, says on"
    let lockedOnRule = "A switch turned on while settings.json cannot be written is off at once, Settings says why, the file is unchanged and nothing is named at quit; after an outside edit a scan reads, the bytes put back and a quit, the file still says off"
    let relinkRule = "A waiting status line or events off stays with the folder it was made for, whatever the link leads to by the retry"
    let listOnRule = "A status line or events Turn on or Repair that says done leaves settings.json and Settings holding the login's folder to the letter, and the file no other entry for that folder; one that does not says why"
    let intakeRule = "A status line or event message is taken exactly from the logins Settings lists for that kind, and only from one settings.json, as last read or written, lists"
    let otherLine = "Other changes made in Settings"
    let quitSwitches: [(WritableKeyPath<AppSettings, Bool>, String)] = [
        (\.extras.keepAwake, "Keep the Mac awake while a session is working"),
        (\.extras.outageBadges, "Show outages on the cards"),
        (\.integrations.claudeBackgroundSessions, "Show Claude background sessions"),
        (\.integrations.claudeUsageRequest, "Ask Anthropic for Claude usage")
    ]
    let quitRule = "Every switch Settings showed otherwise than the file a restart reads is named at quit, and every other setting together, once the owner changed something there"
    let readOnlyRule = "Asking whether to answer or end only reads: nothing Settings holds changes"
    func fail(_ rule: String, _ trace: [String]) {
        if failures[rule] == nil { failures[rule] = trace.joined(separator: "; ") }
    }
    func withSentinel(_ data: Data?) -> Data {
        let read = data.map { AnsweringRecord.decode($0) } ?? AnsweringRecord()
        guard var record = read else { return data ?? Data() }
        record.insertPath(sentinel)
        return (try? record.encoded()) ?? Data()
    }

    for sequence in 0..<sequences {
        let meanwhile = Meanwhile()
        var configured = SettingsStore(directory: root.appendingPathComponent("q\(sequence)"))
        meanwhile.url = configured.answeringURL
        configured.beforeAnsweringWrite = { meanwhile.run() }
        let store = configured
        try? fm.createDirectory(at: store.directory, withIntermediateDirectories: true)
        // Login folders moved aside by a replacement, taken away at the end.
        var asides: [String] = []
        let link = root.appendingPathComponent("l\(sequence)").path
        // The login the link leads to now; nil while it is not there.
        var linked: String? = logins.randomElement(using: &random)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: linked!)
        let endingAtStart = Bool.random(using: &random)
        try? Data(#"{"apps":{"endLingeringProcesses":\#(endingAtStart)}}"#.utf8).write(to: store.settingsURL)
        var keeper = SettingsKeeper(store: store)
        // The owner changed something in the window since the app last read
        // settings.json or saved: only then must the quit question name what a restart
        // reads otherwise. Cleared at every read and save that may have taken the file
        // in, so it never claims more than the app knows.
        var windowTouched = false
        // The app's scan timer, every 20 seconds: both files read again once the stamp
        // moved, and the answering record whatever the stamp says.
        var lastStamp = store.stamp()
        func tick() {
            let now = store.stamp()
            guard now != lastStamp else { return keeper.reloadRecord() }
            lastStamp = now
            keeper.reload()
            windowTouched = false
            if folderMode != 0o000 { outsideSinceRead = false }
        }
        // The step of each login's latest grant and latest stop; -1 is never.
        var granted = Dictionary(uniqueKeysWithValues: logins.map { ($0, -1) }), stopped = granted
        var endingGranted = endingAtStart ? 0 : -1, endingStopped = -1
        // The owner's latest word on automatic ending was off: in Settings, by Reset,
        // by Start a new record, or in the record by hand. Only then may the app write
        // it off in settings.json.
        var endingChoiceOff = false
        // Logins stopped through the link since the last launch: a quit line names
        // the link, not the login.
        var stoppedThroughLink: Set<String> = []
        // 0o755 open, 0o500 locked (no writes), 0o000 closed (no search).
        var folderMode = 0o755
        // How the record was made unreadable, and what it held before, to put back.
        var damage: (kind: Int, before: Data?)?
        // The sound as last set in the window, and whether a restart could lose it
        // without the owner having been told.
        var windowSound = false, windowAtRisk = false
        var trace: [String] = []
        var step = 0
        // settings.json was written from outside since the app last read it for sure, so
        // until the next such read Settings may still show what it held before.
        var outsideSinceRead = false
        func writeOutside(_ data: Data) -> Bool {
            guard (try? data.write(to: store.settingsURL)) != nil else { return false }
            outsideSinceRead = true
            return true
        }
        func save() {
            keeper.save()
            windowTouched = false
        }
        // A flip of a switch in Settings. An on reads settings.json and either writes
        // it whole or is refused, so what the window held is in the file or was taken
        // from it; an off waits like any change.
        func flip(_ path: WritableKeyPath<AppSettings, Bool>) {
            var next = keeper.settings
            next[keyPath: path].toggle()
            keeper.edit(next)
            // A window change the on's read dropped is shown in Settings until the next flip.
            if keeper.notice?.hasPrefix("settings.json was changed outside") == true { windowAtRisk = false }
            if next[keyPath: path] {
                windowTouched = false
                if folderMode != 0o000 { outsideSinceRead = false }
            } else {
                windowTouched = true
            }
        }
        // A login named directly, or through the link: the name used, and the login
        // it leads to now.
        func pick() -> (name: String, login: String?) {
            if Bool.random(using: &random) { return (link, linked) }
            let login = logins.randomElement(using: &random)!
            return (login, login)
        }
        func short(_ name: String) -> String { name == link ? "L" : String(name.suffix(1)) }
        func stop(_ picked: (name: String, login: String?)) {
            keeper.stopAnswering(home: picked.name)
            guard let login = picked.login else { return }
            stopped[login] = step
            if picked.name == link { stoppedThroughLink.insert(login) }
        }
        func asideCount() -> Int {
            ((try? fm.contentsOfDirectory(atPath: store.directory.path)) ?? []).filter { $0.hasPrefix("answering.unreadable") }.count
        }

        // Quit and start again, as the app does: what Settings shows and whether the
        // owner touched it are taken first, then the files are read and saved.
        func quit() {
            trace.append("quit")
            let shown = keeper.settings, touchedNow = windowTouched
            keeper.flush()
            let warned = keeper.unsavedChanges
            if warned.contains(otherLine) { droppedNamed += 1 }
            // Every switch Settings showed otherwise than the file the restart reads is
            // named, and every other setting together, once the owner touched the
            // window. Not judged while the folder is closed: the app cannot read the
            // file then either.
            if touchedNow, folderMode != 0o000, let file = store.read().settings {
                for (path, name) in quitSwitches where file[keyPath: path] != shown[keyPath: path] {
                    if warned.contains("\(name): \(shown[keyPath: path] ? "on" : "off")") { switchesNamed += 1 } else { fail(quitRule, trace) }
                }
                if file.notices.sound != shown.notices.sound, !warned.contains(otherLine) { fail(quitRule, trace) }
            }
            // Sometimes the owner mends the folder and the record before starting
            // the app again, with the files as they are.
            if Bool.random(using: &random) {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
                folderMode = 0o755
                if damage?.kind == 1 {
                    try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.answeringURL.path)
                    damage = nil
                }
                trace.append("mended")
            }
            trace.append("relaunch")
            relaunches += 1
            if !warned.isEmpty { warnedRelaunches += 1 }
            // The owner chose "Quit anyway": what the question named is given up.
            for each in logins where warned.contains(where: { $0.contains(each) || $0.contains("every login") }) { granted[each] = step }
            if warned.contains(where: { $0.contains(link) }) { stoppedThroughLink.forEach { granted[$0] = step } }
            stoppedThroughLink = []
            if warned.contains(where: { $0.hasPrefix("End Claude processes") }) { endingGranted = step }
            if warned.contains("End Claude processes left behind by an editor: on") { endingChoiceOff = true }
            keeper = SettingsKeeper(store: store)
            lastStamp = store.stamp()
            if folderMode != 0o000 { outsideSinceRead = false }
            for each in logins where keeper.answers(home: each) && stopped[each]! >= granted[each]! {
                fail("A relaunch answers only for a login the quit question named, or one granted last", trace)
            }
            if keeper.endsLingeringProcesses, endingStopped >= endingGranted {
                fail("A relaunch has automatic ending on only if the quit question named it, or it was turned on last", trace)
            }
            // What settings.json holds, also while the folder is closed and the
            // relaunch could not read it.
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
            let fileSound = store.read().settings?.notices.sound
            try? fm.setAttributes([.posixPermissions: folderMode], ofItemAtPath: store.directory.path)
            let named = warned.contains(otherLine)
            if windowAtRisk, fileSound != windowSound, !named {
                fail("A change made in Settings that a restart loses was named at quit", trace)
            }
            windowSound = keeper.settings.notices.sound
            windowAtRisk = false
            windowTouched = false
        }

        for _ in 1...steps {
            step += 1
            let event = Int.random(in: 0..<28, using: &random)
            let recordBefore = fm.contents(atPath: store.answeringURL.path)
            let fileEndingBefore = endingInFile(store)
            switch event {
            case 0, 1:
                let picked = pick()
                trace.append("turn on \(short(picked.name))")
                if turnOnAnswering(keeper, home: picked.name, ticket: keeper.stops.ticket) == nil {
                    if let login = picked.login { granted[login] = step }
                } else if damage?.kind == 0, fm.contents(atPath: store.answeringURL.path) != recordBefore {
                    fail("Turn on never touches a record that cannot be read", trace)
                }
            case 2:
                let name = pick().name
                let other = pick()
                trace.append("turn on \(short(name)) racing a stop of \(short(other.name))")
                let ticket = keeper.stops.ticket
                stop(other)
                if turnOnAnswering(keeper, home: name, ticket: ticket) == nil { fail("A Turn on begun before a stop never answers", trace) }
            case 3, 4:
                let picked = pick()
                trace.append("stop \(short(picked.name))")
                stop(picked)
            case 5:
                let name = pick().name
                trace.append("repair \(short(name))")
                keeper.finished(.answering, .repair, login: .init(home: name), ticket: keeper.stops.ticket)
                if fm.contents(atPath: store.answeringURL.path) != recordBefore { fail("Repair never changes the record", trace) }
            case 6:
                let named = logins.filter { _ in Bool.random(using: &random) }
                let on = Bool.random(using: &random)
                trace.append("settings.json by hand: answering \(named.map(short)), ending \(on)")
                let list = named.map { "\"\($0)\"" }.joined(separator: ",")
                guard writeOutside(Data(#"{"apps":{"endLingeringProcesses":\#(on)},"integrations":{"claudeAnswering":[\#(list)]}}"#.utf8)) else {
                    trace.append("not written")
                    break
                }
                // A hand-written off is the owner's off from that moment; the next use of
                // automatic ending reads settings.json and stops.
                if on {
                    endingGranted = step
                } else {
                    endingStopped = step
                    endingChoiceOff = true
                    handOffs += 1
                }
            case 7:
                let named = logins.filter { _ in Bool.random(using: &random) }
                let off = Bool.random(using: &random)
                trace.append("record by hand: \(named.map(short)), ending off \(off)")
                var record = AnsweringRecord(endingOff: off)
                for each in named { record.add(each) }
                try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.answeringURL.path)
                guard let data = try? record.encoded(), (try? data.write(to: store.answeringURL)) != nil else {
                    // A locked folder with no file to write over: nothing changed.
                    if damage?.kind == 1 { try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.answeringURL.path) }
                    trace.append("not written")
                    break
                }
                damage = nil
                // What acts reads the record itself, so a login left out is stopped at
                // once, whether the app's timer has run or not.
                let timed = Bool.random(using: &random)
                if timed {
                    trace.append("timer")
                    tick()
                }
                for each in logins {
                    if named.contains(each) {
                        granted[each] = step
                    } else {
                        if granted[each]! > stopped[each]! { handRemovals += 1 }
                        stopped[each] = step
                    }
                }
                if !off { endingGranted = step }
                // An off here is the owner's; taking it out only lifts the hold and says
                // nothing about the setting itself. A new off stops automatic ending; the
                // same bytes again change nothing.
                if off { endingChoiceOff = true }
                if off, data != recordBefore { endingStopped = step }
                if !timed { untimedUses += 1 }
                let followed = logins.allSatisfy { named.contains($0) || !keeper.answers(home: $0) } && !(off && keeper.endsLingeringProcesses)
                if !followed { fail("A record changed on disk is followed by the very next use, with or without a timer run", trace) }
            case 8 where damage == nil:
                let kind = Int.random(in: 0..<2, using: &random)
                trace.append(kind == 0 ? "record garbled" : "record closed")
                damage = (kind, recordBefore)
                if kind == 0 {
                    if (try? junk.write(to: store.answeringURL)) == nil { damage = nil }
                } else if recordBefore == nil || (try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.answeringURL.path)) == nil {
                    damage = nil
                }
            case 8, 9:
                guard let current = damage else { continue }
                trace.append("record put back")
                guard (try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.answeringURL.path)) != nil else {
                    trace.append("not put back")
                    break
                }
                if current.kind == 0 {
                    let putBack = current.before.map { (try? $0.write(to: store.answeringURL)) != nil } ?? ((try? fm.removeItem(at: store.answeringURL)) != nil)
                    guard putBack else {
                        trace.append("not put back")
                        break
                    }
                }
                damage = nil
            case 10:
                folderMode = [0o755, 0o500, 0o000].filter { $0 != folderMode }.randomElement(using: &random)!
                trace.append(["folder opened", "folder locked", "folder closed"][[0o755, 0o500, 0o000].firstIndex(of: folderMode)!])
                // No timer run: the timer runs every 20 seconds, and what acts reads the
                // record itself, so a folder closed, opened and closed again with an
                // action in between needs none.
                try? fm.setAttributes([.posixPermissions: folderMode], ofItemAtPath: store.directory.path)
            case 11:
                trace.append("timer")
                tick()
                let unreadable = damage != nil || folderMode == 0o000
                if unreadable, !keeper.answering.isEmpty { fail("Nothing is answered once the app's timer finds the record unreadable", trace) }
                if unreadable, keeper.endsLingeringProcesses { fail("Automatic ending is off once the app's timer finds the record unreadable", trace) }
            case 12:
                // The switch as Settings shows it, flipped.
                let on = !keeper.settings.apps.endLingeringProcesses
                trace.append("ending \(on ? "on" : "off") in Settings")
                flip(\.apps.endLingeringProcesses)
                if on, keeper.settings.apps.endLingeringProcesses { endingGranted = step }
                // Refused: settings.json or the record could not be written, so it stays off.
                if on, !keeper.settings.apps.endLingeringProcesses {
                    if keeper.notice?.contains("Automatic ending could not be turned on") != true { fail("An on in Settings that is refused says why", trace) }
                    refusedOns += 1
                }
                if !on { endingStopped = step }
                endingChoiceOff = !keeper.settings.apps.endLingeringProcesses
                if Bool.random(using: &random) { save() }
            case 13:
                trace.append("reset")
                keeper.reset()
                windowTouched = true
                stopped = stopped.mapValues { _ in step }
                endingStopped = step
                endingChoiceOff = true
                windowSound = keeper.settings.notices.sound
                windowAtRisk = true
            case 14:
                trace.append("start a new record")
                let asideBefore = asideCount()
                // Only a start that replaced the file is the owner's "everything off".
                if keeper.startNewRecord() == nil, asideCount() > asideBefore {
                    trace.append("replaced")
                    windowTouched = true
                    newRecords += 1
                    damage = nil
                    stopped = stopped.mapValues { _ in step }
                    endingStopped = step
                    endingChoiceOff = true
                }
            case 15:
                let sound = !keeper.settings.notices.sound
                trace.append("sound \(sound) in Settings")
                var next = keeper.settings
                next.notices.sound = sound
                keeper.edit(next)
                windowTouched = true
                windowSound = sound
                windowAtRisk = true
                if Bool.random(using: &random) { save() }
            case 16:
                let target = Bool.random(using: &random) ? nil : logins.randomElement(using: &random)
                trace.append(target.map { "link to \(short($0))" } ?? "link taken away")
                if keeper.unsavedChanges.contains(where: { $0.contains(link) }) { movedWhileWaiting += 1 }
                try? fm.removeItem(atPath: link)
                if let target { try? fm.createSymbolicLink(atPath: link, withDestinationPath: target) }
                linked = target
            case 17:
                // Garbage once, a record once, or a record on every try.
                let kind = Int.random(in: 0..<3, using: &random)
                let garbage = kind == 0, everyTry = kind == 2
                let picked = pick()
                let turningOn = Bool.random(using: &random)
                let writerNames = logins.filter { _ in Bool.random(using: &random) }
                let writerOff = Bool.random(using: &random)
                let written = everyTry ? "\(writerNames.map(short)), ending off \(writerOff), on every try" : garbage ? "garbage" : "a record"
                trace.append("\(written) written meanwhile, then \(turningOn ? "turn on" : "stop") \(short(picked.name))")
                let firedBefore = meanwhile.fired
                // A Reset that waits takes every entry out, the new one's too.
                let everyLoginWaits = keeper.unsavedChanges.contains { $0.contains("every login") }
                if everyTry {
                    meanwhile.changes = (1...4).map { round in
                        var other = AnsweringRecord(endingOff: writerOff)
                        for each in writerNames { other.add(each) }
                        other.insertPath("\(sentinel)-\(round)")
                        let bytes = (try? other.encoded()) ?? Data()
                        return { _ in bytes }
                    }
                } else {
                    meanwhile.changes = [garbage ? { _ in junk } : withSentinel]
                }
                var turnedOn: String?
                if turningOn {
                    if turnOnAnswering(keeper, home: picked.name, ticket: keeper.stops.ticket) == nil { turnedOn = picked.login }
                } else {
                    stop(picked)
                }
                meanwhile.changes = []
                let fired = meanwhile.fired - firedBefore
                // The other writer's record is a grant or a stop like a hand edit, made
                // before the app's own change, which a Turn on that went through follows.
                if everyTry, fired > 0 {
                    for each in logins where each != turnedOn {
                        if writerNames.contains(each) { granted[each] = step } else { stopped[each] = step }
                    }
                    if writerOff {
                        endingStopped = step
                        endingChoiceOff = true
                    } else {
                        endingGranted = step
                    }
                }
                if fired == 3 {
                    everyTryWins += 1
                    for each in logins where !writerNames.contains(each) && AnsweringRecord.lists(keeper.answering, home: each) {
                        fail("After another writer changed the record on every try, Settings shows the record as that writer left it", trace)
                    }
                }
                if let turnedOn { granted[turnedOn] = step }
                guard fired > 0 else { break }
                overlaps += 1
                if garbage {
                    damage = (0, meanwhile.found)
                    if fm.contents(atPath: store.answeringURL.path) != junk { fail("A record changed between the app's read and its write is not written over", trace) }
                } else if !everyLoginWaits, store.readAnsweringRecord()?.folders.contains(where: { $0.hasPrefix(sentinel) }) != true {
                    fail("A record changed between the app's read and its write is not written over", trace)
                }
            case 21:
                let (path, name) = quitSwitches.randomElement(using: &random)!
                let outside = (awake: Bool.random(using: &random), outages: Bool.random(using: &random), sound: Bool.random(using: &random), background: Bool.random(using: &random))
                trace.append("\(name) flipped and back in Settings")
                flip(path)
                flip(path)
                // A save with nothing to write reads nothing, so the window still counts
                // as touched.
                if !keeper.needsSave, Bool.random(using: &random) {
                    trace.append("save with nothing to write")
                    keeper.save()
                }
                if let ending = store.read().settings?.apps.endLingeringProcesses {
                    trace.append("settings.json changed outside: awake \(outside.awake), outages \(outside.outages), sound \(outside.sound), background \(outside.background)")
                    let text = #"{"apps":{"endLingeringProcesses":\#(ending)},"extras":{"keepAwake":\#(outside.awake),"outageBadges":\#(outside.outages)},"integrations":{"claudeBackgroundSessions":\#(outside.background)},"notices":{"sound":\#(outside.sound)}}"#
                    _ = writeOutside(Data(text.utf8))
                }
                quit()
            case 22:
                // Another folder at the login's path: its grant was for the folder moved.
                let login = logins.randomElement(using: &random)!
                let aside = "\(login)-aside-\(sequence)-\(step)"
                trace.append("\(short(login)) moved aside, another folder put there")
                guard (try? fm.moveItem(atPath: login, toPath: aside)) != nil else { break }
                try? fm.createDirectory(atPath: login, withIntermediateDirectories: true)
                asides.append(aside)
                stopped[login] = step
                replacedFolders += 1
            case 26:
                // Stopped where it was moved to, then moved back: the stop was for the folder.
                let login = logins.randomElement(using: &random)!
                let away = "\(login)-away-\(sequence)-\(step)"
                trace.append("\(short(login)) moved away, stopped there, moved back")
                guard (try? fm.moveItem(atPath: login, toPath: away)) != nil else { break }
                stop((away, login))
                if (try? fm.moveItem(atPath: away, toPath: login)) == nil { asides.append(away) }
                roundTrips += 1
            case 23:
                guard damage == nil else { continue }
                trace.append("ending on not saved, record off, record moved aside, settings.json changed outside")
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
                var permitting = store.readAnsweringRecord() ?? AnsweringRecord()
                permitting.endingOff = false
                _ = writeOutside(Data(#"{"apps":{"endLingeringProcesses":false}}"#.utf8))
                try? permitting.encoded().write(to: store.answeringURL)
                tick()
                // An unsaved change in the window dropped by this read is shown in
                // Settings; the ending switch flipped next clears that notice.
                if keeper.notice?.hasPrefix("settings.json was changed outside") == true { windowAtRisk = false }
                try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path)
                var on = keeper.settings
                on.apps.endLingeringProcesses = true
                keeper.edit(on)
                if keeper.settings.apps.endLingeringProcesses { fail(lockedOnRule, trace) }
                save()
                var vetoing = permitting
                vetoing.endingOff = true
                try? vetoing.encoded().write(to: store.answeringURL)
                tick()
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
                try? fm.moveItem(at: store.answeringURL, to: store.directory.appendingPathComponent("answering.moved-\(step).json"))
                _ = writeOutside(Data(#"{"apps":{"endLingeringProcesses":false},"notch":{"width":90}}"#.utf8))
                tick()
                save()
                if keeper.endsLingeringProcesses || endingInFile(store) != false { fail(endingRule, trace) }
                try? fm.setAttributes([.posixPermissions: folderMode], ofItemAtPath: store.directory.path)
                // The record's off was the owner's last word; with the record gone no
                // login is answered.
                endingStopped = step
                endingChoiceOff = true
                stopped = stopped.mapValues { _ in step }
                endingSequences += 1
            case 24:
                guard let target = linked, folderMode != 0o000, store.read().settings != nil else { continue }
                let other = logins.filter { $0 != target }.randomElement(using: &random)!
                let part = Bool.random(using: &random) ? ClaudeIntegration.Part.hooks : .statusLine
                trace.append("\(part) on for \(short(target)) and \(short(other)), off through L while unsaved, L to \(short(other)), outside edit")
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
                // Settings first takes in the file as it is, so the two Turn ons are saved.
                tick()
                keeper.finished(part, .turnOn, login: .init(home: target), ticket: keeper.stops.ticket)
                keeper.finished(part, .turnOn, login: .init(home: other), ticket: keeper.stops.ticket)
                save()
                let bothSaved = store.read().settings.map { [target, other].allSatisfy($0.integrations.logins(part).contains) } ?? false
                guard bothSaved else {
                    trace.append("not saved")
                    try? fm.setAttributes([.posixPermissions: folderMode], ofItemAtPath: store.directory.path)
                    break
                }
                try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path)
                keeper.finished(part, .turnOff, login: .init(home: link), ticket: keeper.stops.ticket)
                save()
                try? fm.removeItem(atPath: link)
                try? fm.createSymbolicLink(atPath: link, withDestinationPath: other)
                linked = other
                if var outside = store.read().settings {
                    outside.notch.width = outside.notch.width == 90 ? 91 : 90
                    _ = (try? JSONEncoder().encode(outside)).map(writeOutside)
                }
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
                tick()
                let inMemory = keeper.settings.integrations.logins(part)
                save()
                let inFile = store.read().settings?.integrations.logins(part) ?? []
                let (gone, kept) = (Bridge.loginFolder(target), Bridge.loginFolder(other))
                if inMemory.contains(gone) || !inMemory.contains(kept) || inFile.contains(gone) || !inFile.contains(kept) { fail(relinkRule, trace) }
                try? fm.setAttributes([.posixPermissions: folderMode], ofItemAtPath: store.directory.path)
                relinkedWaits += 1
            case 25:
                // The review's M1a steps for a switch off in settings.json: turned on while
                // the file cannot be written, an outside edit only a scan's read sees, the
                // bytes and access put back. Refused at once, nothing of it is left.
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
                tick()
                if keeper.notice?.hasPrefix("settings.json was changed outside") == true { windowAtRisk = false }
                let kind = Int.random(in: 0..<5, using: &random)
                let target = logins.randomElement(using: &random)!
                func shown(_ settings: AppSettings?) -> Bool? {
                    guard let settings else { return nil }
                    switch kind {
                    case 0: return settings.apps.endLingeringProcesses
                    case 1: return settings.extras.keepAwake
                    case 2: return settings.extras.outageBadges
                    case 3: return settings.integrations.claudeBackgroundSessions
                    default: return settings.integrations.isOn(.hooks, home: target)
                    }
                }
                guard shown(keeper.settings) == false, shown(store.read().settings) == false, let original = fm.contents(atPath: store.settingsURL.path) else {
                    try? fm.setAttributes([.posixPermissions: folderMode], ofItemAtPath: store.directory.path)
                    break
                }
                let name = ["automatic ending", "keep-awake", "outages", "background sessions", "events for \(short(target))"][kind]
                trace.append("\(name) on while settings.json cannot be written, an outside edit a scan reads, the bytes put back")
                try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path)
                let message: String?
                if kind == 4 {
                    message = keeper.finished(.hooks, .turnOn, login: .init(home: target), ticket: keeper.stops.ticket)
                } else {
                    var next = keeper.settings
                    switch kind {
                    case 0: next.apps.endLingeringProcesses = true
                    case 1: next.extras.keepAwake = true
                    case 2: next.extras.outageBadges = true
                    default: next.integrations.claudeBackgroundSessions = true
                    }
                    keeper.edit(next)
                    message = keeper.notice
                }
                let refusedAtOnce = shown(keeper.settings) == false && message?.contains("could not be turned on") == true
                    && fm.contents(atPath: store.settingsURL.path) == original
                if !refusedAtOnce { fail(lockedOnRule, trace) }
                if Bool.random(using: &random), writeOutside(Data(#"{"notch":{"width":90}}"#.utf8)) {
                    _ = keeper.endsLingeringProcesses
                    _ = try? original.write(to: store.settingsURL)
                }
                try? fm.setAttributes([.posixPermissions: folderMode], ofItemAtPath: store.directory.path)
                if fm.contents(atPath: store.settingsURL.path) == original { outsideSinceRead = false }
                lockedOnsRefused += 1
            case 27:
                // A status line or events Turn on, Repair or Turn off, for a login named
                // directly or through the link, sometimes after that list was edited by
                // hand, with other spacing: the link's own path put in, or logins taken out.
                let part = Bool.random(using: &random) ? ClaudeIntegration.Part.hooks : .statusLine
                let picked = pick()
                let action = [ClaudeIntegration.Installed.Action.turnOn, .repair, .turnOff].randomElement(using: &random)!
                guard let target = picked.login else { continue }
                if Bool.random(using: &random), folderMode != 0o000, let data = fm.contents(atPath: store.settingsURL.path),
                   var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    var integrations = root["integrations"] as? [String: Any] ?? [:]
                    let entries = ([link] + logins).filter { _ in Bool.random(using: &random) }
                    integrations[part == .hooks ? "claudeHooks" : "claudeStatusLine"] = entries
                    root["integrations"] = integrations
                    if let edited = try? JSONSerialization.data(withJSONObject: root, options: [.withoutEscapingSlashes]), writeOutside(edited) {
                        trace.append("\(part) list by hand: \(entries.map(short))")
                    }
                }
                trace.append("\(part) \(action) \(short(picked.name))")
                let message = keeper.finished(part, action, login: .init(home: picked.name), ticket: keeper.stops.ticket)
                listActions += 1
                if action == .turnOff {
                    windowTouched = true
                    break
                }
                if folderMode != 0o000 { outsideSinceRead = false }
                guard message == nil else {
                    if message?.contains("could not be turned on") != true { fail(listOnRule, trace) }
                    listRefused += 1
                    break
                }
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
                let inFile = store.read().settings?.integrations.logins(part) ?? []
                try? fm.setAttributes([.posixPermissions: folderMode], ofItemAtPath: store.directory.path)
                let folder = Bridge.loginFolder(target)
                let others = inFile.filter { !$0.utf8.elementsEqual(folder.utf8) && Bridge.namesLogin($0, folder) }
                let shown = keeper.settings.integrations.logins(part).contains { $0.utf8.elementsEqual(folder.utf8) }
                if !inFile.contains(where: { $0.utf8.elementsEqual(folder.utf8) }) || !others.isEmpty || !shown { fail(listOnRule, trace) }
                listOnsDone += 1
            default:
                quit()
            }
            let byOwner = event == 6 || event == 12 || event == 13
            // A record saying off, once the app has read it, is the latest word, also over
            // an on from Settings turned on against another revision of it.
            if !keeper.settings.apps.endLingeringProcesses, keeper.recordReadable, store.readAnsweringRecord()?.endingOff == true { endingChoiceOff = true }
            if !byOwner, fileEndingBefore == true, endingInFile(store) == false, !endingChoiceOff {
                fail("The app writes automatic ending off in settings.json only for the owner's own off, or a record saying off", trace)
            }
            // No switch is on in Settings that settings.json, as the app last read or wrote
            // it, does not have; one written outside since counts at the next read.
            if !outsideSinceRead {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
                let file = store.read().settings
                try? fm.setAttributes([.posixPermissions: folderMode], ofItemAtPath: store.directory.path)
                if let file {
                    onsChecked += 1
                    for (path, _) in quitSwitches + [(\AppSettings.apps.endLingeringProcesses, "")] where keeper.settings[keyPath: path] && !file[keyPath: path] {
                        fail(onRule, trace)
                    }
                    for part in [ClaudeIntegration.Part.statusLine, .hooks] {
                        let inFile = file.integrations.logins(part)
                        for entry in keeper.settings.integrations.logins(part) where !inFile.contains(where: { $0.utf8.elementsEqual(entry.utf8) }) {
                            fail(onRule, trace)
                        }
                    }
                    // What the listener would take now, by the lists Settings holds: only
                    // from a login the file lists for that kind.
                    for home in logins + [link] {
                        for kind in [Bridge.Kind.statusline, .hook] {
                            let part: ClaudeIntegration.Part = kind == .hook ? .hooks : .statusLine
                            let folder = Bridge.loginFolder(home)
                            func lists(_ entries: Set<String>) -> Bool { entries.contains { Bridge.loginFolder($0).utf8.elementsEqual(folder.utf8) } }
                            let taken = SessionEvidenceStore.takes(BridgeMessage(kind: kind, home: home, sentAt: .now, fields: [:]), from: keeper.settings.integrations)
                            if taken { intakeTaken += 1 }
                            if taken != lists(keeper.settings.integrations.logins(part)) || (taken && !lists(file.integrations.logins(part))) { fail(intakeRule, trace) }
                        }
                    }
                }
            }
            // The app's own uses between steps, as a hold, a click or a scan makes them.
            let held = (keeper.settings, keeper.needsSave, keeper.notice, keeper.problem, keeper.unsavedChanges, keeper.answering)
            _ = keeper.answeringNow
            _ = keeper.endsLingeringProcesses
            if held != (keeper.settings, keeper.needsSave, keeper.notice, keeper.problem, keeper.unsavedChanges, keeper.answering) { fail(readOnlyRule, trace) }
            // Shown in Settings, or saved: either way no longer lost without a word.
            if keeper.notice?.hasPrefix("settings.json was changed outside") == true { windowAtRisk = false }
            if windowAtRisk, !keeper.needsSave, store.read().settings?.notices.sound == windowSound { windowAtRisk = false }
            if damage != nil || folderMode == 0o000 { unreadableSteps += 1 }
            if folderMode == 0o500 { lockedSteps += 1 }
            if folderMode == 0o000 { closedSteps += 1 }
            for each in logins where keeper.answers(home: each) && stopped[each]! >= granted[each]! {
                fail("Answering is on for a login only if its latest grant came after its latest stop", trace)
            }
            if keeper.endsLingeringProcesses, endingStopped >= endingGranted {
                fail("Automatic ending is on only if it was turned on after it was last turned off", trace)
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.answeringURL.path)
        try? fm.removeItem(at: store.directory)
        try? fm.removeItem(atPath: link)
        for aside in asides { try? fm.removeItem(atPath: aside) }
    }
    let rules = [
        "Answering is on for a login only if its latest grant came after its latest stop",
        "A relaunch answers only for a login the quit question named, or one granted last",
        "Automatic ending is on only if it was turned on after it was last turned off",
        "A relaunch has automatic ending on only if the quit question named it, or it was turned on last",
        "Repair never changes the record",
        "Turn on never touches a record that cannot be read",
        "A Turn on begun before a stop never answers",
        "Nothing is answered once the app's timer finds the record unreadable",
        "Automatic ending is off once the app's timer finds the record unreadable",
        "The app writes automatic ending off in settings.json only for the owner's own off, or a record saying off",
        "A change made in Settings that a restart loses was named at quit",
        "A record changed between the app's read and its write is not written over",
        "A record changed on disk is followed by the very next use, with or without a timer run",
        "After another writer changed the record on every try, Settings shows the record as that writer left it",
        "An on in Settings that is refused says why",
        quitRule,
        readOnlyRule,
        endingRule,
        relinkRule,
        listOnRule,
        intakeRule,
        onRule,
        lockedOnRule
    ]
    for rule in rules {
        expect(failures[rule] == nil, "\(sequences) random sequences: \(rule)\(failures[rule].map { " (first failure: \($0))" } ?? "")")
    }
    expect(relaunches > sequences && warnedRelaunches > 0 && unreadableSteps > sequences && lockedSteps > sequences / 2 && closedSteps > sequences / 2,
           "The random sequences reach relaunches, warnings at quit, unreadable records, locked and closed folders (\(relaunches), \(warnedRelaunches), \(unreadableSteps), \(lockedSteps), \(closedSteps))")
    expect(movedWhileWaiting > 0 && droppedNamed > 0 && overlaps > sequences / 10 && newRecords > 0 && handRemovals > 0 && refusedOns > 0 && untimedUses > 0 && everyTryWins > 0
           && handOffs > 0 && switchesNamed > 0 && replacedFolders > 0 && endingSequences > 0 && relinkedWaits > 0 && lockedOnsRefused > 0 && roundTrips > 0 && onsChecked > sequences
           && listActions > sequences / 2 && listOnsDone > 0 && listRefused > 0 && intakeTaken > 0,
           "The random sequences reach a link moved while a stop through it waits, a window change dropped at quit, another writer between a read and a write, a new record, a login taken out by hand, an on in Settings refused, a use right after a hand edit with no timer run, another writer winning every try, automatic ending turned off by hand in settings.json, a switch shown otherwise than the file named at quit, a login folder replaced, the automatic ending sequence, a waiting login switch with its link moved, a switch turned on while settings.json cannot be written, a login stopped where it was moved to, then moved back, the on rule judged, status line and events actions, ones done and refused, and messages taken (\(movedWhileWaiting), \(droppedNamed), \(overlaps), \(newRecords), \(handRemovals), \(refusedOns), \(untimedUses), \(everyTryWins), \(handOffs), \(switchesNamed), \(replacedFolders), \(endingSequences), \(relinkedWaits), \(lockedOnsRefused), \(roundTrips), \(onsChecked), \(listActions), \(listOnsDone), \(listRefused), \(intakeTaken))")
}

/// Turn on for answering as the app makes it: the login taken at the click, the plan
/// worked out for it, the change the sheet showed confirmed and made, then the grant.
/// The login's settings.json starts empty each time, so the entry is always the one
/// written for this name. A login folder that is not there is never offered by the
/// app, so it is refused before anything.
@MainActor func turnOnAnswering(_ keeper: SettingsKeeper, home: String, ticket: Int) -> String? {
    guard Bridge.folderIdentity(home) != nil else { return "No such login folder." }
    let login = ClaudeIntegration.Login(home: home)
    try? FileManager.default.removeItem(at: ClaudeIntegration.settingsURL(home: URL(fileURLWithPath: login.folder)))
    do {
        let plan = try ClaudeIntegration.installPlan(.answering, login: login, bridge: answeringHelper, version: ClaudeIntegration.Version(2, 1, 284))
        return keeper.finished(try ClaudeIntegration.apply(plan), ticket: ticket)
    } catch {
        return (error as? ClaudeIntegration.Refusal)?.description ?? error.localizedDescription
    }
}

let answeringHelper = "/Applications/AgentNotch.app/Contents/Helpers/agentnotch-bridge"

extension AnsweringRecord {
    /// The paths of the entries, for checks that only ask which paths are listed.
    var folders: Set<String> { Set(answering.map(\.folder)) }

    /// An entry for a path that is no folder here, as another writer might add one.
    mutating func insertPath(_ path: String) {
        answering.insert(Entry(folder: path, device: 0, inode: 0))
    }
}

/// Automatic ending as settings.json holds it; nil when the file can't be read.
private func endingInFile(_ store: SettingsStore) -> Bool? {
    guard let data = FileManager.default.contents(atPath: store.settingsURL.path),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let apps = root["apps"] as? [String: Any] else { return nil }
    return apps["endLingeringProcesses"] as? Bool
}

/// Removes a test folder whose subfolders a check may have left locked.
private func removeUnlocked(_ folder: URL) {
    let fm = FileManager.default
    if let items = fm.enumerator(atPath: folder.path) {
        for case let item as String in items {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent(item).path)
        }
    }
    try? fm.removeItem(at: folder)
}
