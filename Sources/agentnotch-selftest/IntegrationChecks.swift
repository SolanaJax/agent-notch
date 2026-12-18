import AgentNotchBridgeKit
import AgentNotchCore
import Darwin
import Foundation

/// Checks for the opt-in Claude sources that need no helper binary: the settings
/// installer on temporary folders, the order-keeping JSON it edits with, the
/// evidence store, the background session listing, and the defaults.

@MainActor func runIntegrationChecks() {
    runOrderedJSONChecks()
    runExactTextChecks()
    runInstallerChecks()
    runEvidenceChecks()
    runAgentListChecks()
    runIntegrationSettingsChecks()
    runInstallerRoundTripChecks()
}

// MARK: OrderedJSON

@MainActor func runOrderedJSONChecks() {
    let written = "{\n  \"model\": \"opus\",\n  \"ratio\": 1.50,\n  \"list\": [\n    1,\n    true,\n    null\n  ],\n  \"empty\": {},\n  \"none\": [],\n  \"text\": \"tab\\there \\\"q\\\" é\"\n}"
    let parsed = try? OrderedJSON.parse(Data(written.utf8))
    expect(parsed?.rendered() == written, "A settings file written as Claude Code writes it renders back byte for byte")
    expect(parsed?.objectPairs?.map(\.key) == ["model", "ratio", "list", "empty", "none", "text"], "Key order is kept")
    expect(parsed?["ratio"] == .number("1.50"), "A number keeps its spelling")
    expect(parsed?["text"]?.stringValue == "tab\there \"q\" é", "Escapes are read")
    expect((try? OrderedJSON.parse(Data(#"{"a":"\ud83d\ude00"}"#.utf8)))?["a"]?.stringValue == "😀", "A surrogate pair is read as one character")
    let refused = [
        "{ // comment\n \"a\": 1 }", "{\"a\": 1,}", "[1,]", "{\"a\" 1}", "{'a': 1}", "01", "1.", "\"open", "{\"a\": 1} x", "", "NaN",
        "\"\\ud800\"", "\"a\u{01}b\""
    ]
    expect(refused.allSatisfy { (try? OrderedJSON.parse(Data($0.utf8))) == nil }, "Anything not strict JSON is refused: comments, trailing commas, stray text, lone surrogates")
    let deep = String(repeating: "[", count: 500) + String(repeating: "]", count: 500)
    expect((try? OrderedJSON.parse(Data(deep.utf8))) == nil, "Nesting deep enough to exhaust the stack is refused")
    let a = try? OrderedJSON.parse(Data(#"{"x":1,"y":{"p":[1,2],"q":2.0}}"#.utf8))
    let b = try? OrderedJSON.parse(Data(#"{"y":{"q":2.0,"p":[1,2]},"x":1}"#.utf8))
    expect(a.flatMap { a in b.map { a.sameContent(as: $0) } } == true && a != b, "Content equality ignores key order; exact equality does not")
    let big = try? OrderedJSON.parse(Data(#"{"id":9007199254740993}"#.utf8))
    let bigger = try? OrderedJSON.parse(Data(#"{"id":9007199254740992}"#.utf8))
    expect(big.flatMap { a in bigger.map { a.sameContent(as: $0) } } == false, "Two large numbers that differ are not the same content, though they are the same as doubles")
    func duplicate(_ text: String) -> String? {
        do { _ = try OrderedJSON.parse(Data(text.utf8)); return nil } catch { return (error as? OrderedJSON.ParseError)?.duplicateKey }
    }
    expect(duplicate(#"{"a":1,"a":1}"#) == "a" && duplicate(#"{"x":{"hooks":{},"b":2,"hooks":[]}}"#) == "hooks" && duplicate(#"[{"k":1},{"k":2}]"#) == nil && (try? OrderedJSON.parse(Data(#"[{"k":1},{"k":2}]"#.utf8))) != nil,
           "A key written twice in one object, at any depth, is refused and named; the same key in two objects is fine")
    let roundTrip = OrderedJSON.object([("s", .string("line\nbreak\u{02}"))]).rendered()
    expect((try? OrderedJSON.parse(Data(roundTrip.utf8)))?["s"]?.stringValue == "line\nbreak\u{02}", "Control characters are escaped and read back")
}

/// The same Unicode scalars in the same order, written here from the definition and
/// not taken from the code under test. Swift's `==` would call each pair below equal.
func exact(_ a: String, _ b: String) -> Bool {
    Array(a.unicodeScalars) == Array(b.unicodeScalars)
}

/// JSON text, keys and values alike, is told apart by its exact Unicode scalars, as
/// Claude Code (JavaScript) tells it apart: two spellings of one accented letter, or
/// the Kelvin sign and `K`, are different text however Swift compares them.
@MainActor func runExactTextChecks() {
    let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
    expect(composed == decomposed && !exact(composed, decomposed), "The test pair is one text to Swift's == and two texts to JSON")
    expect(OrderedJSON.string(composed) != .string(decomposed), "Two spellings of an accented value are two different values")
    let keyed = OrderedJSON.object([(composed, .number("1"))]), rekeyed = OrderedJSON.object([(decomposed, .number("1"))])
    expect(keyed != rekeyed && !keyed.sameContent(as: rekeyed), "Two spellings of an accented key are two different objects, also as content")
    expect(keyed[decomposed] == nil && keyed[composed] == .number("1"), "A key is found only by its own spelling")
    expect(keyed.setting(decomposed, to: .null).objectPairs?.count == 2, "Setting a key by its other spelling adds a key, and leaves the first alone")
    let both = "{\"\(composed)\": 1, \"\(decomposed)\": 2}"
    expect((try? OrderedJSON.parse(Data(both.utf8)))?.objectPairs?.count == 2, "Two spellings of one accented key are two keys, not a key written twice")
    let kelvin = try? OrderedJSON.parse(Data("{\"\u{212A}\": 1}".utf8))
    expect("\u{212A}" == "K" && kelvin?["K"] == nil && kelvin?["\u{212A}"] == .number("1"), "A key written with the Kelvin sign is not the key K, though Swift's == says it is")

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("agentnotch-exact-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let bridge = "/Applications/Agent Notch.app/Contents/Helpers/agentnotch-bridge"
    var count = 0
    func home(_ text: String) -> URL {
        count += 1
        let home = root.appendingPathComponent("login-\(count)")
        try? fm.createDirectory(at: home, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: ClaudeIntegration.settingsURL(home: home))
        return home
    }
    func run(_ install: Bool, _ part: ClaudeIntegration.Part, _ home: URL) -> Bool {
        let plan = try? install
            ? ClaudeIntegration.installPlan(part, home: home, bridge: bridge, version: ClaudeIntegration.Version(2, 1, 284))
            : ClaudeIntegration.uninstallPlan(part, home: home)
        return plan.map { (try? ClaudeIntegration.apply($0)) != nil } ?? false
    }
    func pairs(_ home: URL) -> [(key: String, value: OrderedJSON)] {
        fm.contents(atPath: ClaudeIntegration.settingsURL(home: home).path).flatMap { try? OrderedJSON.parse($0) }?.objectPairs ?? []
    }
    func write(_ home: URL, _ pairs: [(key: String, value: OrderedJSON)]) {
        try? Data((OrderedJSON.object(pairs).rendered() + "\n").utf8).write(to: ClaudeIntegration.settingsURL(home: home))
    }

    // The reviewer's case: a value changed between the two spellings while ours is
    // in. Taking ours out keeps the edit rather than putting the old copy back.
    let valueHome = home("{\n  \"model\": \"\(composed)\"\n}\n")
    let valueInstalled = run(true, .hooks, valueHome)
    write(valueHome, pairs(valueHome).map { exact($0.key, "model") ? ($0.key, .string(decomposed)) : $0 })
    let valueRemoved = run(false, .hooks, valueHome)
    let valueKept = pairs(valueHome).first { exact($0.key, "model") }?.value.stringValue.map { exact($0, decomposed) } ?? false
    expect(valueInstalled && valueRemoved && valueKept, "A value edited from one spelling of an accented letter to the other while installed keeps the edit on uninstall")

    // The same for an object key.
    let keyHome = home("{\n  \"\(composed)\": true\n}\n")
    let keyInstalled = run(true, .statusLine, keyHome)
    write(keyHome, pairs(keyHome).map { exact($0.key, composed) ? (decomposed, $0.value) : $0 })
    let keyRemoved = run(false, .statusLine, keyHome)
    let keys = pairs(keyHome).map(\.key)
    expect(keyInstalled && keyRemoved && keys.contains { exact($0, decomposed) } && !keys.contains { exact($0, composed) },
           "A key edited from one spelling of an accented letter to the other while installed keeps the edit on uninstall")

    // A quote with a combining mark after it is still a quote to the shell: it is
    // escaped in the command we write, so the shell reads the folder back exactly.
    let oddHome = "/tmp/agentnotch-x'\u{301}y"
    let echo = Process()
    echo.executableURL = URL(fileURLWithPath: "/bin/sh")
    echo.arguments = ["-c", ClaudeIntegration.hookCommand(bridge: "/bin/echo", home: oddHome)]
    let output = Pipe()
    echo.standardOutput = output
    echo.standardError = FileHandle.nullDevice
    try? echo.run()
    echo.waitUntilExit()
    let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    expect(exact(printed, "hook --home \(oddHome)\n"), "A folder holding a quote with a combining mark after it reaches the shell exactly as it is")
}

// MARK: Installer

@MainActor func runInstallerChecks() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("agentnotch-installer-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let bridge = "/Applications/Agent Notch.app/Contents/Helpers/agentnotch-bridge"
    let version = ClaudeIntegration.Version(2, 1, 284)
    var homeCount = 0
    func freshHome(_ contents: Data? = nil) -> URL {
        homeCount += 1
        let home = root.appendingPathComponent("login-\(homeCount)")
        try? fm.createDirectory(at: home, withIntermediateDirectories: true)
        if let contents { try? contents.write(to: ClaudeIntegration.settingsURL(home: home)) }
        return home
    }
    func settings(_ home: URL) -> Data? { fm.contents(atPath: ClaudeIntegration.settingsURL(home: home).path) }
    func backup(_ home: URL) -> Data? { fm.contents(atPath: ClaudeIntegration.settingsURL(home: home).path + ClaudeIntegration.backupSuffix) }
    func install(_ part: ClaudeIntegration.Part, _ home: URL, bridge path: String = bridge, version: ClaudeIntegration.Version? = version) -> Bool {
        guard let plan = try? ClaudeIntegration.installPlan(part, home: home, bridge: path, version: version) else { return false }
        return (try? ClaudeIntegration.apply(plan)) != nil
    }
    func uninstall(_ part: ClaudeIntegration.Part, _ home: URL) -> Bool {
        guard let plan = try? ClaudeIntegration.uninstallPlan(part, home: home) else { return false }
        return (try? ClaudeIntegration.apply(plan)) != nil
    }
    func parsed(_ home: URL) -> OrderedJSON? { settings(home).flatMap { try? OrderedJSON.parse($0) } }

    // Versions.
    expect(ClaudeIntegration.Version("2.1.284 (Claude Code)") == version && ClaudeIntegration.Version("claude 2.1.335") == ClaudeIntegration.Version(2, 1, 335) && ClaudeIntegration.Version("nonsense") == nil, "The Claude Code version is read from its --version line")
    expect(ClaudeIntegration.events(for: version)?.count == 11 && ClaudeIntegration.events(for: version)?.contains("Interrupt") == false, "Interrupt is not installed for a version without it")
    expect(ClaudeIntegration.events(for: ClaudeIntegration.Version(2, 1, 335))?.last == "Interrupt", "Interrupt is installed where the version has it")
    expect(ClaudeIntegration.events(for: nil) == ClaudeIntegration.baseEvents && ClaudeIntegration.events(for: ClaudeIntegration.Version(2, 1, 77)) == nil, "An unknown version gets the base set; a version older than the set gets nothing")
    let excluded = ["PreToolUse", "PostToolUse", "PostToolUseFailure", "MessageDisplay", "InstructionsLoaded", "WorktreeCreate"]
    expect(!ClaudeIntegration.baseEvents.contains { excluded.contains($0) }, "Tool-level events, MessageDisplay, InstructionsLoaded and WorktreeCreate are never installed")

    // No file at all.
    let empty = freshHome()
    expect(install(.statusLine, empty) && backup(empty) == nil, "With no settings file, installing creates one and keeps no backup")
    let created = parsed(empty)?["statusLine"]
    expect(created?["type"]?.stringValue == "command" && created?["command"]?.stringValue == ClaudeIntegration.statusLineCommand(bridge: bridge, home: empty.path, wrapping: nil), "The new status line is our command")
    expect(uninstall(.statusLine, empty) && settings(empty) == Data("{}\n".utf8), "Removing it again leaves an empty settings object, not a deleted file")

    // An empty file, and one of whitespace.
    for contents in [Data(), Data("  \n".utf8)] {
        let home = freshHome(contents)
        expect(install(.hooks, home) && backup(home) == contents, "An empty settings file is treated as {} and backed up as it was")
        expect(uninstall(.hooks, home) && settings(home) == contents && backup(home) == nil, "Removing ours puts an empty file back byte for byte and drops the backup")
    }

    // Someone else's hooks and status line.
    guard let others = try? Data(contentsOf: fixtures.appendingPathComponent("claude/claude-settings-others.json")) else {
        expect(false, "The settings fixture is readable")
        return
    }
    let home = freshHome(others)
    guard let preview = try? ClaudeIntegration.installPlan(.statusLine, home: home, bridge: bridge, version: version) else {
        expect(false, "A plan is made for a valid settings file")
        return
    }
    expect(preview.preview.contains("~/bin/line.sh --color 'auto'") && preview.preview.contains(ClaudeIntegration.settingsURL(home: home).path + ClaudeIntegration.backupSuffix), "The preview names the wrapped command and where the backup goes")
    expect(settings(home) == others, "Making a plan changes nothing on disk")
    expect((try? ClaudeIntegration.apply(preview)) != nil && backup(home) == others, "Installing keeps a byte-for-byte backup beside the file")
    let line = parsed(home)?["statusLine"]
    let command = line?["command"]?.stringValue ?? ""
    expect(command.contains("--wrap ") && command.hasSuffix("\n~/bin/line.sh --color 'auto'") && line?["padding"] == .number("1"), "Someone else's status line is wrapped, its own options kept, and it runs on its own if the helper goes")
    expect(install(.hooks, home), "Hooks install beside someone else's hooks")
    let hooks = parsed(home)?["hooks"]
    let stop = hooks?["Stop"]?.arrayValue ?? []
    expect(stop.count == 2 && stop.first?["hooks"]?.arrayValue?.first?["command"]?.stringValue == "say done", "Someone else's Stop hook stays first and untouched")
    expect(hooks?["PreToolUse"]?.arrayValue?.count == 1, "An event we do not install is untouched")
    expect(ClaudeIntegration.baseEvents.allSatisfy { (hooks?[$0]?.arrayValue ?? []).contains { $0["hooks"]?.arrayValue?.first?["command"]?.stringValue == ClaudeIntegration.hookCommand(bridge: bridge, home: home.path) } }, "Every base event gets our entry")
    let ours = hooks?["SessionEnd"]?.arrayValue?.last?["hooks"]?.arrayValue?.first
    expect(ours?["async"] == .bool(true) && ours?["timeout"] == .number("10"), "Our hook entries run in the background with a short timeout")
    expect(parsed(home)?["model"]?.stringValue == "opus" && parsed(home)?["ratio"] == .number("1.50") && parsed(home)?["enabledPlugins"] == .object([]), "Other settings are kept as written")
    expect(backup(home) == others, "A second part installed later does not replace the backup with a file that already has ours")
    let found = ClaudeIntegration.installed(home: home)
    expect(found.statusLine && found.hookEvents.count == 11 && found.helperPaths == [bridge] && !found.helpersPresent(), "The installed check finds both parts and sees the helper is not there")

    // Install twice.
    let again = try? ClaudeIntegration.installPlan(.hooks, home: home, bridge: bridge, version: version)
    let againLine = try? ClaudeIntegration.installPlan(.statusLine, home: home, bridge: bridge, version: version)
    expect(again?.changesNothing == true && againLine?.changesNothing == true, "Installing again changes nothing")

    // Repair to a new helper path.
    let moved = "/Users/test/Apps/AgentNotch.app/Contents/Helpers/agentnotch-bridge"
    expect(install(.statusLine, home, bridge: moved) && install(.hooks, home, bridge: moved), "Repair rewrites entries for a moved helper")
    let repaired = ClaudeIntegration.installed(home: home)
    let repairedLine = parsed(home)?["statusLine"]?["command"]?.stringValue ?? ""
    expect(repaired.helperPaths == [moved] && repaired.hookEvents.count == 11 && repairedLine.components(separatedBy: "--wrap").count == 2 && repairedLine.hasSuffix("\n~/bin/line.sh --color 'auto'"), "A repair keeps one entry per event and wraps the original once, not ourselves")
    expect((parsed(home)?["hooks"]?["Stop"]?.arrayValue ?? []).count == 2, "A repair does not add a second entry")
    expect(install(.hooks, home, bridge: moved, version: ClaudeIntegration.Version(2, 1, 335)) && ClaudeIntegration.installed(home: home).hookEvents.contains("Interrupt"), "An upgrade adds Interrupt")
    expect(install(.hooks, home, bridge: moved, version: version) && !ClaudeIntegration.installed(home: home).hookEvents.contains("Interrupt") && parsed(home)?["hooks"]?["Interrupt"] == nil, "A repair for an older version takes Interrupt out again")

    // Uninstall restores, in either order, and twice is harmless.
    expect(uninstall(.hooks, home) && backup(home) != nil, "Removing one part keeps the backup while the other is installed")
    expect(uninstall(.statusLine, home) && settings(home) == others && backup(home) == nil, "Removing the last part puts the file back byte for byte and drops the backup")
    expect((try? ClaudeIntegration.uninstallPlan(.statusLine, home: home))?.changesNothing == true && (try? ClaudeIntegration.uninstallPlan(.hooks, home: home))?.changesNothing == true, "Removing again changes nothing")
    let reversed = freshHome(others)
    expect(install(.hooks, reversed) && install(.statusLine, reversed) && uninstall(.statusLine, reversed) && uninstall(.hooks, reversed) && settings(reversed) == others, "Installed and removed in the other order, the file also comes back byte for byte")

    // A change made by someone else meanwhile.
    let edited = freshHome(others)
    _ = install(.statusLine, edited)
    if var root = parsed(edited) {
        root = root.setting("theme", to: .string("dark"))
        try? Data((root.rendered() + "\n").utf8).write(to: ClaudeIntegration.settingsURL(home: edited))
    }
    expect(uninstall(.statusLine, edited) && parsed(edited)?["theme"]?.stringValue == "dark" && parsed(edited)?["statusLine"]?["command"]?.stringValue == "~/bin/line.sh --color 'auto'" && backup(edited) != nil,
           "With another change made meanwhile, removal takes out only ours, keeps that change, and keeps the backup")

    // The wrapped status line comes back from our own command even without a backup.
    let noBackup = freshHome(others)
    _ = install(.statusLine, noBackup)
    try? fm.removeItem(atPath: ClaudeIntegration.settingsURL(home: noBackup).path + ClaudeIntegration.backupSuffix)
    expect(uninstall(.statusLine, noBackup) && parsed(noBackup)?["statusLine"] == (try? OrderedJSON.parse(others))?["statusLine"], "With the backup gone, the wrapped status line is still put back exactly")

    // Refusals change nothing.
    for name in ["claude-settings-comments.json", "claude-settings-trailing-comma.json"] {
        guard let bad = try? Data(contentsOf: fixtures.appendingPathComponent("claude/\(name)")) else { continue }
        let badHome = freshHome(bad)
        var refusal: ClaudeIntegration.Refusal?
        do { _ = try ClaudeIntegration.installPlan(.hooks, home: badHome, bridge: bridge, version: version) } catch { refusal = error as? ClaudeIntegration.Refusal }
        expect(refusal == .notJSON && settings(badHome) == bad && backup(badHome) == nil, "A settings file with comments or a trailing comma is refused and left alone (\(name))")
        expect(ClaudeIntegration.installed(home: badHome).problem != nil, "The installed check says why a file cannot be read (\(name))")
    }
    let shapes: [(String, ClaudeIntegration.Part, ClaudeIntegration.Refusal)] = [
        ("[1, 2]", .hooks, .notAnObject),
        (#"{"hooks": []}"#, .hooks, .unexpectedShape("hooks")),
        (#"{"hooks": {"Stop": {"hooks": []}}}"#, .hooks, .unexpectedShape("hooks")),
        (#"{"hooks": {"Stop": [{"hooks": "say"}]}}"#, .hooks, .unexpectedShape("hooks")),
        (#"{"statusLine": "echo hi"}"#, .statusLine, .unexpectedShape("statusLine")),
        (#"{"statusLine": {"type": "static", "text": "hi"}}"#, .statusLine, .unexpectedShape("statusLine")),
        (#"{"statusLine": {"type": "command"}}"#, .statusLine, .unexpectedShape("statusLine")),
        (#"{"statusLine": {"type": "command", "command": ""}}"#, .statusLine, .unexpectedShape("statusLine")),
        (#"{"statusLine": {"type": "command", "command": 7}}"#, .statusLine, .unexpectedShape("statusLine")),
        (#"{"model": "a", "model": "b"}"#, .statusLine, .duplicateKey("model")),
        (#"{"hooks": {"Stop": [{"hooks": [], "matcher": "x", "hooks": []}]}}"#, .answering, .duplicateKey("hooks"))
    ]
    for (text, part, expected) in shapes {
        let shapeHome = freshHome(Data(text.utf8))
        var refusal: ClaudeIntegration.Refusal?
        do { _ = try ClaudeIntegration.installPlan(part, home: shapeHome, bridge: bridge, version: version) } catch { refusal = error as? ClaudeIntegration.Refusal }
        expect(refusal == expected && settings(shapeHome) == Data(text.utf8) && backup(shapeHome) == nil, "An unexpected shape, or a key written twice, is refused and left alone: \(text)")
    }
    // Found by the round trips below: each failed on the code before this check.
    let emptyHooks = Data("{\n  \"hooks\": {\"Stop\": []}\n}\n".utf8)
    let emptyHome = freshHome(emptyHooks)
    expect(install(.hooks, emptyHome) && uninstall(.hooks, emptyHome) && settings(emptyHome) == emptyHooks && backup(emptyHome) == nil,
           "An empty hook list there before comes back byte for byte when ours is taken out")
    let reordered = Data(#"{"statusLine": {"padding": 0, "type": "command", "command": "~/line.sh"}}"#.utf8)
    let reorderedHome = freshHome(reordered)
    let firstWrap = install(.statusLine, reorderedHome) ? settings(reorderedHome) : nil
    expect(firstWrap != nil && (try? ClaudeIntegration.installPlan(.statusLine, home: reorderedHome, bridge: bridge, version: version))?.changesNothing == true,
           "A status line whose keys are in another order is wrapped once, and turning it on again changes nothing")
    var tooOld: ClaudeIntegration.Refusal?
    do { _ = try ClaudeIntegration.installPlan(.hooks, home: freshHome(), bridge: bridge, version: ClaudeIntegration.Version(2, 0, 10)) } catch { tooOld = error as? ClaudeIntegration.Refusal }
    expect(tooOld == .versionTooOld(ClaudeIntegration.Version(2, 0, 10)), "Events are refused for a Claude Code too old to know them")

    // The file changing between the preview and the change.
    let racing = freshHome(Data(#"{"model": "opus"}"#.utf8))
    if let plan = try? ClaudeIntegration.installPlan(.hooks, home: racing, bridge: bridge, version: version) {
        try? Data(#"{"model": "sonnet"}"#.utf8).write(to: ClaudeIntegration.settingsURL(home: racing))
        var refusal: ClaudeIntegration.Refusal?
        do { try ClaudeIntegration.apply(plan) } catch { refusal = error as? ClaudeIntegration.Refusal }
        expect(refusal == .settingsChanged && settings(racing) == Data(#"{"model": "sonnet"}"#.utf8) && backup(racing) == nil, "A file changed since the preview is not written")
    }

    // A file that cannot be read is never taken for no file.
    expect((try? fm.contentsOfDirectory(atPath: empty.path)) == ["settings.json"], "Creating settings.json where there was none leaves nothing else in the folder")
    func entry(_ url: URL) -> (mode: Int?, file: Int?, link: String?) {
        let found = try? fm.attributesOfItem(atPath: url.path)
        return (found?[.posixPermissions] as? Int, found?[.systemFileNumber] as? Int, try? fm.destinationOfSymbolicLink(atPath: url.path))
    }
    let theirs = Data(#"{"model": "theirs"}"#.utf8)
    let appearing: [(String, (URL) -> Void)] = [
        ("a file AgentNotch may not read", { url in
            try? theirs.write(to: url)
            try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        }),
        ("a readable file", { url in try? theirs.write(to: url) }),
        ("a link that leads nowhere", { url in try? fm.createSymbolicLink(atPath: url.path, withDestinationPath: url.path + ".gone") })
    ]
    for (name, put) in appearing {
        let late = freshHome()
        let url = ClaudeIntegration.settingsURL(home: late)
        guard let plan = try? ClaudeIntegration.installPlan(.hooks, home: late, bridge: bridge, version: version), plan.original == nil else {
            expect(false, "A plan is made for a login with no settings.json (\(name))")
            continue
        }
        put(url)
        let before = entry(url)
        var refusal: ClaudeIntegration.Refusal?
        do { try ClaudeIntegration.apply(plan) } catch { refusal = error as? ClaudeIntegration.Refusal }
        let after = entry(url)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let bytesKept = before.link != nil || settings(late) == theirs
        expect(refusal == .settingsChanged && after.mode == before.mode && after.file == before.file && after.link == before.link && bytesKept
               && (try? fm.contentsOfDirectory(atPath: late.path)) == ["settings.json"],
               "No settings.json at the preview, then \(name) put there before the change: refused, and it is left as it was, same bytes, mode and file, with no copy made")
    }
    let unreadableNow: [(String, (URL) -> Void)] = [
        ("a file AgentNotch may not read", { url in
            try? theirs.write(to: url)
            try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        }),
        ("a link that leads nowhere", { url in try? fm.createSymbolicLink(atPath: url.path, withDestinationPath: url.path + ".gone") }),
        ("a folder", { url in try? fm.createDirectory(at: url, withIntermediateDirectories: true) })
    ]
    for (name, put) in unreadableNow {
        let blocked = freshHome()
        let url = ClaudeIntegration.settingsURL(home: blocked)
        put(url)
        let before = entry(url)
        var refusal: ClaudeIntegration.Refusal?
        do { _ = try ClaudeIntegration.installPlan(.hooks, home: blocked, bridge: bridge, version: version) } catch { refusal = error as? ClaudeIntegration.Refusal }
        let refusedAsUnreadable = refusal?.description.hasPrefix("settings.json could not be read") == true
        let after = entry(url)
        let shownUnknown = ClaudeIntegration.installed(home: blocked).problem != nil
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        expect(refusedAsUnreadable && after.mode == before.mode && after.file == before.file && after.link == before.link
               && (try? fm.contentsOfDirectory(atPath: blocked.path)) == ["settings.json"] && shownUnknown,
               "A settings.json that is \(name) is refused when the change is worked out, not taken for no file, and left as it is")
    }

    // A linked settings file stays a link, and its permissions stay.
    let linked = freshHome()
    let target = root.appendingPathComponent("shared-settings.json")
    try? Data(#"{"model": "opus"}"#.utf8).write(to: target)
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    try? fm.createSymbolicLink(at: ClaudeIntegration.settingsURL(home: linked), withDestinationURL: target)
    _ = install(.hooks, linked)
    let stillLink = (try? fm.destinationOfSymbolicLink(atPath: ClaudeIntegration.settingsURL(home: linked).path)) != nil
    let mode = (try? fm.attributesOfItem(atPath: target.path))?[.posixPermissions] as? Int
    expect(stillLink && ClaudeIntegration.installed(home: linked).hooks && mode == 0o600, "A linked settings file stays a link, the target is edited, and its permissions are kept")
    expect(fm.fileExists(atPath: target.path + ClaudeIntegration.backupSuffix), "The backup sits beside the real file")

    // settings.json put somewhere else, or touched at all, while the sheet is open.
    let sameBytes = Data(#"{"model": "opus"}"#.utf8)
    let movedHome = freshHome(sameBytes)
    let movedEntry = ClaudeIntegration.settingsURL(home: movedHome)
    let dotfiles = root.appendingPathComponent("dotfiles-\(homeCount)")
    try? fm.createDirectory(at: dotfiles, withIntermediateDirectories: true)
    let movedTarget = dotfiles.appendingPathComponent("settings.json")
    if let plan = try? ClaudeIntegration.installPlan(.hooks, home: movedHome, bridge: bridge, version: version) {
        try? fm.moveItem(at: movedEntry, to: movedTarget)
        try? fm.createSymbolicLink(at: movedEntry, withDestinationURL: movedTarget)
        var refusal: ClaudeIntegration.Refusal?
        do { try ClaudeIntegration.apply(plan) } catch { refusal = error as? ClaudeIntegration.Refusal }
        let names = Set((try? fm.contentsOfDirectory(atPath: movedHome.path)) ?? []).union((try? fm.contentsOfDirectory(atPath: dotfiles.path)) ?? [])
        expect(refusal == .settingsChanged && entry(movedEntry).link == movedTarget.path && fm.contents(atPath: movedTarget.path) == sameBytes && names == ["settings.json"]
               && refusal?.description == "settings.json for this login changed while the sheet was open. Nothing was changed. Try again.",
               "A plain settings.json at the preview, moved into a dotfiles folder and replaced by a link to it with the same bytes before the change: refused, the link stays a link, the file it leads to is byte for byte the same, and no copy is made")
    } else {
        expect(false, "A plan is made for a plain settings.json")
    }
    let touchedHome = freshHome(sameBytes)
    if let plan = try? ClaudeIntegration.installPlan(.hooks, home: touchedHome, bridge: bridge, version: version) {
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ClaudeIntegration.settingsURL(home: touchedHome).path)
        var refusal: ClaudeIntegration.Refusal?
        do { try ClaudeIntegration.apply(plan) } catch { refusal = error as? ClaudeIntegration.Refusal }
        expect(refusal == .settingsChanged && settings(touchedHome) == sameBytes && backup(touchedHome) == nil,
               "A settings.json whose permissions alone changed while the sheet was open is refused too, with nothing written")
    }
    // The same file reached by another path: a folder link on the way re-pointed at a
    // folder holding a hard link to it, so the stamp and the bytes are the same.
    let hardHome = freshHome()
    let hardRoot = root.appendingPathComponent("hard-\(homeCount)")
    let hardX = hardRoot.appendingPathComponent("x"), hardY = hardRoot.appendingPathComponent("y"), hardVia = hardRoot.appendingPathComponent("via")
    for folder in [hardX, hardY] { try? fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    try? sameBytes.write(to: hardX.appendingPathComponent("settings.json"))
    try? fm.linkItem(at: hardX.appendingPathComponent("settings.json"), to: hardY.appendingPathComponent("settings.json"))
    try? fm.createSymbolicLink(at: hardVia, withDestinationURL: hardX)
    try? fm.createSymbolicLink(at: ClaudeIntegration.settingsURL(home: hardHome), withDestinationURL: hardVia.appendingPathComponent("settings.json"))
    if let plan = try? ClaudeIntegration.installPlan(.hooks, home: hardHome, bridge: bridge, version: version) {
        try? fm.removeItem(at: hardVia)
        try? fm.createSymbolicLink(at: hardVia, withDestinationURL: hardY)
        var refusal: ClaudeIntegration.Refusal?
        do { try ClaudeIntegration.apply(plan) } catch { refusal = error as? ClaudeIntegration.Refusal }
        let inode = { (url: URL) in (try? fm.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? Int }
        expect(refusal == .settingsChanged && fm.contents(atPath: hardX.appendingPathComponent("settings.json").path) == sameBytes
               && inode(hardX.appendingPathComponent("settings.json")) == inode(hardY.appendingPathComponent("settings.json")) && ((try? fm.contentsOfDirectory(atPath: hardX.path)) ?? []) == ["settings.json"],
               "settings.json reached through a folder link re-pointed, while the sheet was open, at another path to the very same file: refused, nothing written to either path")
    } else {
        expect(false, "A plan is made for a settings.json reached through a folder link")
    }
    let linkedFirst = freshHome()
    let linkedTarget = root.appendingPathComponent("linked-first-settings.json")
    try? sameBytes.write(to: linkedTarget)
    try? fm.createSymbolicLink(at: ClaudeIntegration.settingsURL(home: linkedFirst), withDestinationURL: linkedTarget)
    expect(install(.hooks, linkedFirst) && entry(ClaudeIntegration.settingsURL(home: linkedFirst)).link == linkedTarget.path && ClaudeIntegration.installed(home: linkedFirst).hooks
           && fm.contents(atPath: linkedTarget.path) != sameBytes,
           "A settings.json that is a link from the start still installs into the file it leads to, and stays a link")
    let untouchedHome = freshHome(sameBytes)
    expect(install(.hooks, untouchedHome) && entry(ClaudeIntegration.settingsURL(home: untouchedHome)).link == nil && ClaudeIntegration.installed(home: untouchedHome).hooks && backup(untouchedHome) == sameBytes,
           "A plain settings.json left alone while the sheet is open installs as before, with its copy kept")

    // A settings.json larger than any real one is refused whole, never read in part.
    let hugeHome = freshHome()
    let hugeText = #"{"model": "opus", "notes": ""# + String(repeating: "x", count: SettingsStore.largestFile) + #""}"#
    try? Data(hugeText.utf8).write(to: ClaudeIntegration.settingsURL(home: hugeHome))
    let hugeBefore = settings(hugeHome)
    var hugeRefusal: ClaudeIntegration.Refusal?
    do { _ = try ClaudeIntegration.installPlan(.hooks, home: hugeHome, bridge: bridge, version: version) } catch { hugeRefusal = error as? ClaudeIntegration.Refusal }
    expect(hugeRefusal?.description.contains("larger than 4 MB") == true && settings(hugeHome) == hugeBefore && ClaudeIntegration.installed(home: hugeHome).problem != nil,
           "A login's settings.json larger than 4 MB is refused with a message saying so, left exactly as it is, and shown as not known")

    // One the app can read, that the change would push past what it reads: refused
    // before any copy, so Repair and Turn off can still read what is there.
    for part in [ClaudeIntegration.Part.hooks, .answering] {
        let nearHome = freshHome()
        let nearText = #"{"model": "opus", "notes": ""# + String(repeating: "x", count: SettingsStore.largestFile - 200) + #""}"#
        try? Data(nearText.utf8).write(to: ClaudeIntegration.settingsURL(home: nearHome))
        let nearBefore = settings(nearHome)
        let readable = (nearBefore?.count ?? .max) <= SettingsStore.largestFile && ClaudeIntegration.installed(home: nearHome).problem == nil
        var nearRefusal: ClaudeIntegration.Refusal?
        do { _ = try ClaudeIntegration.installPlan(part, home: nearHome, bridge: bridge, version: version) } catch { nearRefusal = error as? ClaudeIntegration.Refusal }
        expect(readable && nearRefusal == .tooLarge && nearRefusal?.description.contains("larger than 4 MB") == true && settings(nearHome) == nearBefore && backup(nearHome) == nil
               && (try? fm.contentsOfDirectory(atPath: nearHome.path)) == ["settings.json"],
               "A login's settings.json just under 4 MB that adding the \(part == .hooks ? "events" : "answering entry") would push over it: refused with a message naming the limit, left byte for byte as it is, and no copy made")
    }

    // A kept copy is read with the same bound: one over it is never read or put back.
    let paddedHome = freshHome(sameBytes)
    let paddedBackup = ClaudeIntegration.settingsURL(home: paddedHome).path + ClaudeIntegration.backupSuffix
    let paddedInstalled = install(.hooks, paddedHome) && fm.contents(atPath: paddedBackup) == sameBytes
    try? (sameBytes + Data(String(repeating: " ", count: SettingsStore.largestFile).utf8)).write(to: URL(fileURLWithPath: paddedBackup))
    let paddedPlan = try? ClaudeIntegration.uninstallPlan(.hooks, home: paddedHome)
    expect(paddedInstalled && paddedPlan != nil && paddedPlan?.removesBackup == false && paddedPlan?.preview.contains("Puts back") == false
           && (paddedPlan?.updated?.count ?? .max) <= SettingsStore.largestFile,
           "A kept copy of settings.json larger than 4 MB is not read or put back on Turn off, even when it holds the same settings")

    // Our entries are recognised by the helper's name, not by position.
    expect(ClaudeIntegration.installed(home: freshHome(Data(#"{"statusLine": {"type": "command", "command": "~/bin/agentnotch-line.sh"}}"#.utf8))).statusLine == false, "A status line that only mentions a similar name is not taken for ours")

    // An option changed on our status line since it went in is what comes back.
    let padded = freshHome(others)
    _ = install(.statusLine, padded)
    if let root = parsed(padded), let line = root["statusLine"] {
        try? Data((root.setting("statusLine", to: line.setting("padding", to: .number("3"))).rendered() + "\n").utf8).write(to: ClaudeIntegration.settingsURL(home: padded))
    }
    expect(uninstall(.statusLine, padded) && parsed(padded)?["statusLine"]?["padding"] == .number("3") && parsed(padded)?["statusLine"]?["command"]?.stringValue == "~/bin/line.sh --color 'auto'", "A status line option changed while ours was in place is kept when ours comes out")
    expect(install(.statusLine, padded), "The status line installs again over the edited one")
    if let root = parsed(padded), let line = root["statusLine"] {
        try? Data((root.setting("statusLine", to: line.setting("padding", to: .number("4"))).rendered() + "\n").utf8).write(to: ClaudeIntegration.settingsURL(home: padded))
    }
    expect(install(.statusLine, padded, bridge: "/Users/test/Moved.app/Contents/Helpers/agentnotch-bridge") && parsed(padded)?["statusLine"]?["padding"] == .number("4"), "A repair keeps an option changed on ours too")

    // Claude Code writes settings.json again when a setting is changed inside it, and
    // puts a hook's keys in its own order. Ours are still ours.
    let keysMoved = freshHome(others)
    _ = install(.hooks, keysMoved)
    if let root = parsed(keysMoved), let hooks = root["hooks"] {
        func turnedHandler(_ handler: OrderedJSON) -> OrderedJSON {
            guard handler["command"]?.stringValue?.contains("agentnotch-bridge' hook ") == true, let pairs = handler.objectPairs else { return handler }
            return .object(Array(pairs.reversed()))
        }
        func turnedGroup(_ group: OrderedJSON) -> OrderedJSON {
            let handlers: [OrderedJSON] = (group["hooks"]?.arrayValue ?? []).map(turnedHandler)
            return group.setting("hooks", to: .array(handlers))
        }
        var events: [(key: String, value: OrderedJSON)] = []
        for event in hooks.objectPairs ?? [] {
            let groups: [OrderedJSON] = (event.value.arrayValue ?? []).map(turnedGroup)
            events.append((key: event.key, value: .array(groups)))
        }
        let moved = OrderedJSON.object(events)
        try? Data((root.setting("hooks", to: moved).rendered() + "\n").utf8).write(to: ClaudeIntegration.settingsURL(home: keysMoved))
    }
    let keysMovedFound = ClaudeIntegration.installed(home: keysMoved)
    expect(parsed(keysMoved)?["hooks"]?["Stop"]?.arrayValue?.last?["hooks"]?.arrayValue?.first?.objectPairs?.first?.key == "timeout" && keysMovedFound.hookEvents.count == 11 && keysMovedFound.state(.hooks) == .on,
           "Our hook entries with their keys in another order still read as installed")
    expect(uninstall(.hooks, keysMoved) && parsed(keysMoved).map { $0.sameContent(as: (try? OrderedJSON.parse(others)) ?? .null) } == true, "And they come out again, leaving what was there before")

    // An entry of ours changed by hand is neither removed nor replaced.
    let customised = freshHome(others)
    _ = install(.hooks, customised)
    var handEdited: Data?
    if let root = parsed(customised), let hooks = root["hooks"], let groups = hooks["Stop"]?.arrayValue, let group = groups.last, let handler = group["hooks"]?.arrayValue?.first {
        let changed = group.setting("hooks", to: .array([handler.setting("timeout", to: .number("30"))]))
        let edited = root.setting("hooks", to: hooks.setting("Stop", to: .array(Array(groups.dropLast()) + [changed])))
        handEdited = Data((edited.rendered() + "\n").utf8)
        try? handEdited?.write(to: ClaudeIntegration.settingsURL(home: customised))
    }
    var editRefusal: ClaudeIntegration.Refusal?
    do { _ = try ClaudeIntegration.uninstallPlan(.hooks, home: customised) } catch { editRefusal = error as? ClaudeIntegration.Refusal }
    expect(handEdited != nil && editRefusal == .editedByHand("hooks") && settings(customised) == handEdited, "Removal is refused, and nothing changes, when one of our hook entries was changed by hand")
    var repairRefusal: ClaudeIntegration.Refusal?
    do { _ = try ClaudeIntegration.installPlan(.hooks, home: customised, bridge: bridge, version: version) } catch { repairRefusal = error as? ClaudeIntegration.Refusal }
    let customisedFound = ClaudeIntegration.installed(home: customised)
    expect(repairRefusal == .editedByHand("hooks") && customisedFound.state(.hooks) == .changed(ClaudeIntegration.Refusal.editedByHand("hooks").description) && customisedFound.hookEvents.count == 11,
           "A repair is refused too, and the installed check says the events are still there, changed by hand")
    let wrappedCommand = freshHome(Data(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"mine.sh && test -x '/x/agentnotch-bridge' && '/x/agentnotch-bridge' hook --home '/h'; exit 0"}]}]}}"#.utf8))
    expect((try? ClaudeIntegration.uninstallPlan(.hooks, home: wrappedCommand)) == nil, "A hook of someone's own that runs our helper inside it is not taken out")

    // A copy kept by an earlier install is never written over.
    let kept = freshHome(others)
    _ = install(.hooks, kept)
    if let root = parsed(kept) {
        try? Data((root.setting("theme", to: .string("dark")).rendered() + "\n").utf8).write(to: ClaudeIntegration.settingsURL(home: kept))
    }
    _ = uninstall(.hooks, kept)
    let afterEdit = settings(kept)
    expect(backup(kept) == others && afterEdit != others, "After an edit, removal keeps the first copy")
    expect(install(.hooks, kept) && backup(kept) == others && fm.contents(atPath: ClaudeIntegration.settingsURL(home: kept).path + ClaudeIntegration.backupSuffix + "-2") == afterEdit, "Installing again keeps the earlier copy and adds a new one under its own name")
    expect(uninstall(.hooks, kept) && settings(kept) == afterEdit && backup(kept) == others && !fm.fileExists(atPath: ClaudeIntegration.settingsURL(home: kept).path + ClaudeIntegration.backupSuffix + "-2"), "Removing that puts back the matching copy and leaves the earlier one alone")

    // A copy changed after the preview is neither put back nor removed.
    let backupEdited = freshHome(others)
    _ = install(.hooks, backupEdited)
    let backupPath = ClaudeIntegration.settingsURL(home: backupEdited).path + ClaudeIntegration.backupSuffix
    if let plan = try? ClaudeIntegration.uninstallPlan(.hooks, home: backupEdited) {
        let before = settings(backupEdited)
        try? Data("someone's own notes\n".utf8).write(to: URL(fileURLWithPath: backupPath))
        var refusal: ClaudeIntegration.Refusal?
        do { try ClaudeIntegration.apply(plan) } catch { refusal = error as? ClaudeIntegration.Refusal }
        expect(plan.removesBackup && refusal == .changedSincePreview && fm.contents(atPath: backupPath) == Data("someone's own notes\n".utf8) && settings(backupEdited) == before,
               "A backup changed since the preview is kept, and nothing is written")
    } else {
        expect(false, "The backup setup plans a removal")
    }

    // Copies after a gap in the numbers are still found, and a new one goes after them.
    let gapped = freshHome(others)
    _ = install(.hooks, gapped)
    let gappedBase = ClaudeIntegration.settingsURL(home: gapped).path + ClaudeIntegration.backupSuffix
    if let root = parsed(gapped) {
        try? Data((root.setting("theme", to: .string("dark")).rendered() + "\n").utf8).write(to: ClaudeIntegration.settingsURL(home: gapped))
    }
    _ = uninstall(.hooks, gapped)
    let gappedEdit = settings(gapped)
    try? Data("an older copy\n".utf8).write(to: URL(fileURLWithPath: gappedBase + "-3"))
    expect(install(.hooks, gapped) && fm.contents(atPath: gappedBase + "-4") == gappedEdit && !fm.fileExists(atPath: gappedBase + "-2"),
           "With a gap in the numbers, a new copy goes after the newest, not into the gap")
    try? fm.removeItem(atPath: gappedBase + "-4")
    try? gappedEdit?.write(to: URL(fileURLWithPath: gappedBase + "-3"))
    expect(uninstall(.hooks, gapped) && settings(gapped) == gappedEdit && !fm.fileExists(atPath: gappedBase + "-3") && fm.contents(atPath: gappedBase) == others,
           "A matching copy after a gap in the numbers is found and put back")

    // Two logins sharing one settings file.
    let first = freshHome(Data(#"{"model": "opus"}"#.utf8))
    let second = freshHome()
    try? fm.removeItem(at: ClaudeIntegration.settingsURL(home: second))
    try? fm.createSymbolicLink(at: ClaudeIntegration.settingsURL(home: second), withDestinationURL: ClaudeIntegration.settingsURL(home: first))
    var sharedRefusal: ClaudeIntegration.Refusal?
    do { _ = try ClaudeIntegration.installPlan(.answering, home: first, bridge: bridge, version: version, otherHomes: [first, second]) } catch { sharedRefusal = error as? ClaudeIntegration.Refusal }
    expect(sharedRefusal == .sharedFile(second.path), "A settings file that is also another login's is refused")
    expect(install(.answering, first), "Without knowing of the other login, the entry is written for the first")
    var otherLogin: ClaudeIntegration.Refusal?
    do { _ = try ClaudeIntegration.installPlan(.answering, home: second, bridge: bridge, version: version) } catch { otherLogin = error as? ClaudeIntegration.Refusal }
    expect(otherLogin == .sharedFile(first.path) && ClaudeIntegration.installed(home: second).state(.answering) == .changed(ClaudeIntegration.Refusal.sharedFile(first.path).description),
           "The other login sees the entry as another login's, not its own, and cannot install over it")

    runHookGroupChecks(freshHome: freshHome, settings: settings, parsed: parsed, install: install)
    runInstalledStateChecks(freshHome: freshHome, install: install, parsed: parsed)
    runRepairAndSpellingChecks(freshHome: freshHome, settings: settings, parsed: parsed, install: install)
}

/// A repair keeps every option the person gave an entry of ours; an answering entry
/// in any spelling never reads as off; Settings can always stop the app answering;
/// and the copies beside the file are numbered without ever trapping.
@MainActor private func runRepairAndSpellingChecks(
    freshHome: (Data?) -> URL,
    settings: (URL) -> Data?,
    parsed: (URL) -> OrderedJSON?,
    install: (ClaudeIntegration.Part, URL, String, ClaudeIntegration.Version?) -> Bool
) {
    let fm = FileManager.default
    let bridge = "/Applications/Agent Notch.app/Contents/Helpers/agentnotch-bridge"
    let moved = "/Users/test/Moved.app/Contents/Helpers/agentnotch-bridge"
    let version = ClaudeIntegration.Version(2, 1, 284)
    func write(_ root: OrderedJSON, to home: URL) -> Data {
        let data = Data((root.rendered() + "\n").utf8)
        try? data.write(to: ClaudeIntegration.settingsURL(home: home))
        return data
    }
    func refused(_ make: () throws -> ClaudeIntegration.Plan) -> Bool {
        do { _ = try make() } catch { return true }
        return false
    }
    func apply(_ make: () throws -> ClaudeIntegration.Plan) -> Bool {
        guard let plan = try? make() else { return false }
        return (try? ClaudeIntegration.apply(plan)) != nil
    }

    // A status line of ours with nothing wrapped inside keeps its options on repair.
    let original = Data(#"{"model": "opus"}"#.utf8 + [0x0A])
    let standalone = freshHome(original)
    if install(.statusLine, standalone, bridge, version), let root = parsed(standalone), let line = root["statusLine"] {
        _ = write(root.setting("statusLine", to: line.setting("padding", to: .number("2")).setting("refreshInterval", to: .number("5"))), to: standalone)
    }
    expect((try? ClaudeIntegration.installPlan(.statusLine, home: standalone, bridge: bridge, version: version))?.changesNothing == true,
           "Installing again over a standalone status line with options added changes nothing")
    let repairedLine = install(.statusLine, standalone, moved, version) ? parsed(standalone)?["statusLine"] : nil
    expect(repairedLine?["padding"] == .number("2") && repairedLine?["refreshInterval"] == .number("5")
           && repairedLine?["command"]?.stringValue == ClaudeIntegration.statusLineCommand(bridge: moved, home: standalone.path, wrapping: nil),
           "A repair of a standalone status line keeps every option added to it, and only its command changes")
    expect(apply { try ClaudeIntegration.uninstallPlan(.statusLine, home: standalone) } && settings(standalone) == original,
           "Removing a standalone status line puts the file back as it was before, byte for byte")

    // Every hook entry of ours with an option added is refused for repair and removal.
    for part in [ClaudeIntegration.Part.hooks, .answering] {
        let event = part == .answering ? "PermissionRequest" : "Stop"
        let home = freshHome(Data(#"{"model": "opus"}"#.utf8))
        guard install(part, home, bridge, version), let root = parsed(home), let hooks = root["hooks"], let groups = hooks[event]?.arrayValue,
              let group = groups.last, let handler = group["hooks"]?.arrayValue?.first else {
            expect(false, "The \(part) option setup installs")
            continue
        }
        let withOption = group.setting("hooks", to: .array([handler.setting("statusMessage", to: .string("Checking"))]))
        let data = write(root.setting("hooks", to: hooks.setting(event, to: .array(Array(groups.dropLast()) + [withOption]))), to: home)
        expect(refused { try ClaudeIntegration.installPlan(part, home: home, bridge: moved, version: version) }
               && refused { try ClaudeIntegration.uninstallPlan(part, home: home) } && settings(home) == data,
               "A \(part) entry with an option added is refused for repair and removal, and the option stays")
    }

    // An answering entry spelt any way the shell would still run it as answering reads
    // as there and changed, never as off, and is not taken for an observe-only entry.
    let home = freshHome(nil)
    let quote = { (text: String) in "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    let quotedHelper = quote(bridge)
    let quotedHome = quote(home.path)
    let spellings = [
        "test -x \(quotedHelper) && \(quotedHelper) hook --home \(quotedHome) --answer; exit 0",
        "/Applications/AgentNotch.app/Contents/Helpers/agentnotch-bridge hook --answer --home \(home.path)",
        "\(quotedHelper) hook '--answer' --home \(quotedHome)",
        "\"\(bridge)\" hook --ans''wer --home \"\(home.path)\"",
        "\(quotedHelper) hook --ans\\wer --home \(quotedHome)"
    ]
    for command in spellings {
        let entry = OrderedJSON.object([("type", .string("command")), ("command", .string(command)), ("timeout", .number("120"))])
        let hooks = OrderedJSON.object([("PermissionRequest", .array([.object([("hooks", .array([entry]))])]))])
        let data = write(OrderedJSON.object([("hooks", hooks)]), to: home)
        let found = ClaudeIntegration.installed(home: home)
        let changed: Bool = if case .changed = found.state(.answering) { true } else { false }
        expect(found.answering && changed && found.state(.hooks) == .off, "An answering entry spelt \(command.debugDescription) reads as there and changed, not as off")
        expect(refused { try ClaudeIntegration.uninstallPlan(.answering, home: home) } && refused { try ClaudeIntegration.installPlan(.answering, home: home, bridge: bridge, version: version) }
               && (try? ClaudeIntegration.uninstallPlan(.hooks, home: home))?.changesNothing == true && settings(home) == data,
               "It is left exactly as it is, by the answering part and by the events part")
    }

    // Settings offers "Stop answering" whenever the app answers for the login,
    // whatever the file holds.
    let off = ClaudeIntegration.Installed()
    var on = off
    on.answering = true
    var changed = on
    changed.problems[.answering] = "edited"
    var unknown = off
    unknown.problem = "unreadable"
    let states = [("off", off), ("on", on), ("changed", changed), ("not known", unknown)]
    for (name, installed) in states {
        expect(installed.actions(for: .answering, answeringOn: true, needsRepair: false).contains(.stopAnswering)
               && !installed.actions(for: .answering, answeringOn: false, needsRepair: false).contains(.stopAnswering)
               && !installed.actions(for: .hooks, answeringOn: true, needsRepair: false).contains(.stopAnswering),
               "With answering \(name) in the file and on in the app, Settings offers Stop answering")
    }
    expect(off.actions(for: .answering, answeringOn: false, needsRepair: false) == [.turnOn] && on.actions(for: .answering, answeringOn: true, needsRepair: false) == [.turnOff, .stopAnswering]
           && on.actions(for: .answering, answeringOn: true, needsRepair: true) == [.repair, .turnOff, .stopAnswering] && changed.actions(for: .answering, answeringOn: false, needsRepair: false) == [],
           "The other buttons follow each part's state")
    expect(on.actions(for: .answering, answeringOn: false, needsRepair: true) == [.turnOn, .turnOff] && on.actions(for: .answering, answeringOn: false, needsRepair: false) == [.turnOn, .turnOff],
           "An answering entry in the file that the answering record does not list offers Turn on, never Repair, which never changes the record")

    // The copies' numbers come from file names, so the next one is checked, not trapped.
    let numbered = freshHome(original)
    let top = ClaudeIntegration.settingsURL(home: numbered).path + ClaudeIntegration.backupSuffix + "-\(Int.max)"
    try? Data("someone's copy\n".utf8).write(to: URL(fileURLWithPath: top))
    var noName: ClaudeIntegration.Refusal?
    do { _ = try ClaudeIntegration.installPlan(.hooks, home: numbered, bridge: bridge, version: version) } catch { noName = error as? ClaudeIntegration.Refusal }
    let copies = (try? fm.contentsOfDirectory(atPath: numbered.path))?.filter { $0.contains(ClaudeIntegration.backupSuffix) } ?? []
    expect(noName == .noBackupName && settings(numbered) == original && copies.count == 1, "With a copy numbered as high as a number goes, installing is refused cleanly and nothing is written")
    expect((try? ClaudeIntegration.uninstallPlan(.hooks, home: numbered))?.changesNothing == true, "Planning a change that needs no copy works beside it")
    try? fm.removeItem(atPath: top)
    let below = ClaudeIntegration.settingsURL(home: numbered).path + ClaudeIntegration.backupSuffix + "-\(Int.max - 1)"
    try? Data("someone's copy\n".utf8).write(to: URL(fileURLWithPath: below))
    expect(install(.hooks, numbered, bridge, version) && fm.fileExists(atPath: ClaudeIntegration.settingsURL(home: numbered).path + ClaudeIntegration.backupSuffix + "-\(Int.max)"),
           "One below the highest number still leaves a name for the next copy")
    let huge = freshHome(original)
    try? Data().write(to: URL(fileURLWithPath: ClaudeIntegration.settingsURL(home: huge).path + ClaudeIntegration.backupSuffix + "-99999999999999999999999"))
    expect(install(.hooks, huge, bridge, version) && fm.fileExists(atPath: ClaudeIntegration.settingsURL(home: huge).path + ClaudeIntegration.backupSuffix),
           "A copy whose number is too big to read is not one of ours, and does not stop an install")
}

/// Only a group exactly as the installer wrote it is taken out or replaced: its event,
/// no matcher, and its one handler. Any other edit to it is refused, for removal and
/// repair alike, and the file is left as it was.
@MainActor private func runHookGroupChecks(
    freshHome: (Data?) -> URL,
    settings: (URL) -> Data?,
    parsed: (URL) -> OrderedJSON?,
    install: (ClaudeIntegration.Part, URL, String, ClaudeIntegration.Version?) -> Bool
) {
    let bridge = "/Applications/Agent Notch.app/Contents/Helpers/agentnotch-bridge"
    let moved = "/Users/test/Moved.app/Contents/Helpers/agentnotch-bridge"
    let version = ClaudeIntegration.Version(2, 1, 284)
    func write(_ root: OrderedJSON, to home: URL) -> Data {
        let data = Data((root.rendered() + "\n").utf8)
        try? data.write(to: ClaudeIntegration.settingsURL(home: home))
        return data
    }
    func refusal(_ make: () throws -> ClaudeIntegration.Plan) -> ClaudeIntegration.Refusal? {
        do { _ = try make() } catch { return error as? ClaudeIntegration.Refusal }
        return nil
    }
    /// Installs `part`, changes the group of ours at `event` with `edit`, and returns
    /// the home and the file as edited.
    func edited(_ part: ClaudeIntegration.Part, event: String, _ edit: (OrderedJSON, [OrderedJSON]) -> OrderedJSON) -> (URL, Data)? {
        let home = freshHome(Data(#"{"model": "opus"}"#.utf8))
        guard install(part, home, bridge, version), let root = parsed(home), let hooks = root["hooks"],
              let groups = hooks[event]?.arrayValue, let ours = groups.last, ours["hooks"] != nil else { return nil }
        let changed = edit(hooks, groups)
        return (home, write(root.setting("hooks", to: changed), to: home))
    }
    let other = OrderedJSON.object([("type", .string("command")), ("command", .string("say hi"))])
    let cases: [(String, ClaudeIntegration.Part, String, (OrderedJSON, [OrderedJSON]) -> OrderedJSON)] = [
        ("A matcher added to the answering group", .answering, "PermissionRequest", { hooks, groups in
            hooks.setting("PermissionRequest", to: .array(Array(groups.dropLast()) + [groups.last!.setting("matcher", to: .string("Bash"))]))
        }),
        ("A matcher added to an events group", .hooks, "Stop", { hooks, groups in
            hooks.setting("Stop", to: .array(Array(groups.dropLast()) + [groups.last!.setting("matcher", to: .string("x"))]))
        }),
        ("Another command added to the answering group", .answering, "PermissionRequest", { hooks, groups in
            let ours = groups.last!
            return hooks.setting("PermissionRequest", to: .array(Array(groups.dropLast()) + [ours.setting("hooks", to: .array((ours["hooks"]?.arrayValue ?? []) + [other]))]))
        }),
        ("The answering group copied twice", .answering, "PermissionRequest", { hooks, groups in
            hooks.setting("PermissionRequest", to: .array(groups + [groups.last!]))
        }),
        ("The answering group moved to another event", .answering, "PermissionRequest", { hooks, groups in
            hooks.setting("PermissionRequest", to: .array(Array(groups.dropLast()))).setting("PreToolUse", to: .array([groups.last!]))
        }),
        ("An events group moved to an event never installed", .hooks, "Stop", { hooks, groups in
            hooks.setting("Stop", to: .array(Array(groups.dropLast()))).setting("PreToolUse", to: .array([groups.last!]))
        })
    ]
    for (name, part, _, edit) in cases {
        guard let (home, data) = edited(part, event: part == .answering ? "PermissionRequest" : "Stop", edit) else {
            expect(false, "\(name): the setup installs")
            continue
        }
        let removal = refusal { try ClaudeIntegration.uninstallPlan(part, home: home) }
        let repair = refusal { try ClaudeIntegration.installPlan(part, home: home, bridge: moved, version: version) }
        let again = refusal { try ClaudeIntegration.installPlan(part, home: home, bridge: bridge, version: version) }
        let isGroupRefusal = { (r: ClaudeIntegration.Refusal?) -> Bool in if case .groupChanged = r { return true } else { return false } }
        expect(isGroupRefusal(removal) && isGroupRefusal(repair) && isGroupRefusal(again) && settings(home) == data,
               "\(name) is refused for removal, repair and install, and the file is left as it was")
        let shown: Bool = if case .changed = ClaudeIntegration.installed(home: home).state(part) { true } else { false }
        expect(shown, "\(name) shows as there but changed, not as off")
    }
}

/// Each part's state is its own: trouble with one never makes another, or itself,
/// read as off.
@MainActor private func runInstalledStateChecks(
    freshHome: (Data?) -> URL,
    install: (ClaudeIntegration.Part, URL, String, ClaudeIntegration.Version?) -> Bool,
    parsed: (URL) -> OrderedJSON?
) {
    let bridge = "/Applications/Agent Notch.app/Contents/Helpers/agentnotch-bridge"
    let version = ClaudeIntegration.Version(2, 1, 284)
    let home = freshHome(Data(#"{"model": "opus"}"#.utf8))
    guard install(.answering, home, bridge, version), install(.hooks, home, bridge, version),
          let root = parsed(home), let hooks = root["hooks"], let groups = hooks["SessionStart"]?.arrayValue,
          let group = groups.last, let handler = group["hooks"]?.arrayValue?.first else {
        expect(false, "The state setup installs answering and the events")
        return
    }
    let changed = group.setting("hooks", to: .array([handler.setting("timeout", to: .number("30"))]))
    try? Data((root.setting("hooks", to: hooks.setting("SessionStart", to: .array(Array(groups.dropLast()) + [changed]))).rendered() + "\n").utf8)
        .write(to: ClaudeIntegration.settingsURL(home: home))
    let found = ClaudeIntegration.installed(home: home)
    expect(found.answering && found.state(.answering) == .on && found.hookEvents.count == 11 && found.problem == nil,
           "An unrelated events entry edited by hand leaves answering shown as on")
    expect(found.state(.hooks) == .changed(ClaudeIntegration.Refusal.editedByHand("hooks").description) && found.state(.statusLine) == .off,
           "The edited events show as there but changed, and the status line as off")

    let unreadable = freshHome(Data("{ // half written".utf8))
    let unknown = ClaudeIntegration.installed(home: unreadable)
    expect(ClaudeIntegration.Part.allCases.allSatisfy { if case .unknown = unknown.state($0) { true } else { false } },
           "A settings file that cannot be read shows every part as not known, never as off")
    let badHooks = freshHome(Data(#"{"hooks": {"Stop": {"hooks": []}}, "statusLine": {"type": "command", "command": "x"}}"#.utf8))
    let shape = ClaudeIntegration.installed(home: badHooks)
    let unknownHooks = [ClaudeIntegration.Part.hooks, .answering].allSatisfy { if case .unknown = shape.state($0) { true } else { false } }
    expect(unknownHooks && shape.state(.statusLine) == .off, "With \"hooks\" in an unexpected shape, both hook parts are not known, and the status line is still told")
    expect(found.helpersMissing && !ClaudeIntegration.installed(home: freshHome(nil)).helpersMissing, "Whether a helper is missing is worked out when the file is read")
}

// MARK: Evidence

@MainActor func runEvidenceChecks() {
    let now = date("2030-01-01T12:00:00Z")
    func hook(_ event: String, _ id: String = "s1", at: Date, _ extra: [String: BridgeMessage.Field] = [:]) -> BridgeMessage {
        var fields: [String: BridgeMessage.Field] = ["hook_event_name": .text(event), "session_id": .text(id)]
        fields.merge(extra) { _, new in new }
        return BridgeMessage(kind: .hook, home: "/Users/test/.claude", sentAt: at, fields: fields)
    }
    func session(state: SessionState = .idle, lastActive: Date) -> AgentSession {
        AgentSession(id: "claude:s1", providerID: "claude", cwd: "/Users/test/work", lastActive: lastActive, state: state, model: "claude-opus-5", branch: nil, gauges: [], completionSignal: false)
    }
    let quiet = session(lastActive: now.addingTimeInterval(-600))

    var store = SessionEvidenceStore()
    store.ingest(hook("UserPromptSubmit", at: now.addingTimeInterval(-60)), receivedAt: now.addingTimeInterval(-60))
    expect(store.applied(to: quiet, now: now).state == .working, "A submitted prompt marks the session working before the transcript says so")
    let once = store
    store.ingest(hook("UserPromptSubmit", at: now.addingTimeInterval(-60)), receivedAt: now.addingTimeInterval(-59))
    expect(store == once, "A duplicate event changes nothing")
    store.ingest(hook("Stop", at: now.addingTimeInterval(-30)), receivedAt: now.addingTimeInterval(-30))
    store.ingest(hook("UserPromptSubmit", at: now.addingTimeInterval(-45)), receivedAt: now.addingTimeInterval(-20))
    let finished = store.applied(to: session(state: .working, lastActive: now.addingTimeInterval(-50)), now: now)
    expect(finished.state == .idle && finished.completionSignal, "An event that arrives late does not undo a newer one")
    expect(store.applied(to: session(state: .working, lastActive: now.addingTimeInterval(-10)), now: now).state == .working, "A transcript record clearly newer than the event wins")
    expect(store.mark(for: "s1", now: now.addingTimeInterval(SessionEvidenceStore.endLife + 1)) == nil, "An end mark ages out")
    var huge = SessionEvidenceStore()
    huge.ingest(hook("Stop", at: now, ["background_tasks": .number(1e300), "session_crons": .number(.greatestFiniteMagnitude)]), receivedAt: now)
    expect(huge.mark(for: "s1", now: now).map { "\($0.lifecycle)" } == "finished(background: 2000)", "A count too large to convert is kept to a sane range, and does not stop the app")

    var working = SessionEvidenceStore()
    working.ingest(hook("UserPromptSubmit", at: now), receivedAt: now)
    expect(working.mark(for: "s1", now: now.addingTimeInterval(SessionEvidenceStore.workingLife - 1)) != nil && working.mark(for: "s1", now: now.addingTimeInterval(SessionEvidenceStore.workingLife + 1)) == nil, "A working mark ages out on its own clock")
    var closed = session(lastActive: now.addingTimeInterval(-600))
    closed.isClosed = true
    expect(working.applied(to: closed, now: now.addingTimeInterval(1)).state == .idle, "A working mark does not reopen a session whose process is gone")
    working.prune(now: now.addingTimeInterval(SessionEvidenceStore.workingLife + 1))
    expect(working == SessionEvidenceStore() || working.mark(for: "s1", now: now) == nil, "Pruning drops aged marks")

    var atScan = SessionEvidenceStore()
    atScan.ingest(hook("Stop", at: now.addingTimeInterval(-900)), receivedAt: now.addingTimeInterval(-900))
    var afterScan = atScan
    afterScan.ingest(hook("UserPromptSubmit", "s2", at: now), receivedAt: now)
    expect(afterScan.sameActivity(for: "s1", as: atScan), "An event for another session since the scan leaves a left-behind process endable")
    var resumed = atScan
    resumed.ingest(hook("PermissionRequest", at: now), receivedAt: now)
    var lineSince = atScan
    lineSince.ingest(BridgeMessage(kind: .statusline, home: "/Users/test/.claude", sentAt: now, fields: ["session_id": .text("s1"), "model.display_name": .text("Opus")]), receivedAt: now)
    expect(!resumed.sameActivity(for: "s1", as: atScan) && !lineSince.sameActivity(for: "s1", as: atScan),
           "A lifecycle event or status line for the session since the scan stops its left-behind process being ended")
    // Activity already there when the scan began is not "new since the scan", so it
    // is weighed on its own: work or a prompt in hand means the session is in use.
    expect(!resumed.allowsEnding("s1", since: resumed, now: now) && !lineSince.allowsEnding("s1", since: lineSince, now: now),
           "A prompt open, or a status line drawn, before the scan began stops the process being ended, though nothing changed since")
    var busyAtScan = SessionEvidenceStore()
    busyAtScan.ingest(hook("UserPromptSubmit", at: now.addingTimeInterval(-60)), receivedAt: now.addingTimeInterval(-60))
    var backgroundAtScan = SessionEvidenceStore()
    backgroundAtScan.ingest(hook("Stop", at: now.addingTimeInterval(-60), ["background_tasks": .number(2)]), receivedAt: now.addingTimeInterval(-60))
    expect(busyAtScan.showsActivity(for: "s1", now: now) && backgroundAtScan.showsActivity(for: "s1", now: now) && resumed.showsActivity(for: "s1", now: now) && lineSince.showsActivity(for: "s1", now: now),
           "A working mark, an open prompt, background work left running and a status line each show the session in use")
    var failedAtScan = SessionEvidenceStore()
    failedAtScan.ingest(hook("StopFailure", at: now.addingTimeInterval(-60), ["error": .text("rate_limit")]), receivedAt: now.addingTimeInterval(-60))
    expect(atScan.allowsEnding("s1", since: atScan, now: now) && failedAtScan.allowsEnding("s1", since: failedAtScan, now: now) && SessionEvidenceStore().allowsEnding("s1", since: SessionEvidenceStore(), now: now),
           "A finished or failed turn, or nothing heard, leaves the process endable")
    expect(!busyAtScan.showsActivity(for: "s1", now: now.addingTimeInterval(SessionEvidenceStore.workingLife + 60))
           && !lineSince.showsActivity(for: "s1", now: now.addingTimeInterval(SessionEvidenceStore.statusLineLife + 1)),
           "Activity counts only while its mark or line is young enough to count")

    var waiting = SessionEvidenceStore()
    waiting.ingest(hook("PermissionRequest", at: now), receivedAt: now)
    let asked = waiting.applied(to: session(state: .working, lastActive: now.addingTimeInterval(-3)), now: now)
    expect(asked.state == .waiting && asked.attention == "permission prompt", "A permission request marks the session waiting")
    expect(waiting.applied(to: session(state: .working, lastActive: now.addingTimeInterval(-3)), now: now, executing: true).state == .working, "A permission request is not believed while a command runs under the session")
    waiting.ingest(hook("Notification", at: now.addingTimeInterval(1), ["notification_type": .text("elicitation_dialog")]), receivedAt: now)
    expect(waiting.applied(to: quiet, now: now.addingTimeInterval(2)).attention == "input needed", "A question from Claude marks the session as needing input")
    waiting.ingest(hook("Notification", at: now.addingTimeInterval(2), ["notification_type": .text("auth_success")]), receivedAt: now)
    expect(waiting.mark(for: "s1", now: now.addingTimeInterval(3))?.event == "Notification" && waiting.applied(to: quiet, now: now.addingTimeInterval(3)).state == .waiting, "A notification that says nothing about state changes nothing")

    var background = SessionEvidenceStore()
    background.ingest(hook("Stop", at: now, ["background_tasks": .number(1)]), receivedAt: now)
    let held = background.applied(to: session(state: .working, lastActive: now.addingTimeInterval(-3)), now: now)
    expect(held.state == .working && !held.completionSignal, "A turn that left background work running is not called finished")

    var failed = SessionEvidenceStore()
    failed.ingest(hook("StopFailure", at: now, ["error": .text("rate_limit")]), receivedAt: now)
    let failure = failed.applied(to: session(state: .working, lastActive: now.addingTimeInterval(-3)), now: now)
    expect(failure.state == .idle && failure.runFailed && failure.completionSignal && failure.failureReason == "hit a usage limit", "A failed turn says why, in plain words")
    expect(SessionEvidenceStore.failureReason("unknown") == nil && SessionEvidenceStore.failureReason("something_new") == nil && SessionEvidenceStore.failureReason("authentication_failed") == "needs signing in again", "Unknown error types give no reason rather than a guess")
    failed.ingest(hook("SessionStart", at: now.addingTimeInterval(5)), receivedAt: now)
    expect(failed.mark(for: "s1", now: now.addingTimeInterval(6)) == nil, "A new session start clears the mark")

    var interrupted = SessionEvidenceStore()
    interrupted.ingest(hook("Interrupt", at: now), receivedAt: now)
    let stopped = interrupted.applied(to: session(state: .working, lastActive: now.addingTimeInterval(-3)), now: now)
    expect(stopped.state == .idle && !stopped.completionSignal, "An interrupt ends the turn without a finished notice")

    var helperAgent = SessionEvidenceStore()
    helperAgent.ingest(hook("SubagentStart", at: now, ["agent_type": .text("")]), receivedAt: now)
    expect(helperAgent.mark(for: "s1", now: now) == nil, "Claude Code's own internal agents do not mark the session working")

    var skewed = SessionEvidenceStore()
    skewed.ingest(hook("UserPromptSubmit", at: now.addingTimeInterval(-7_200)), receivedAt: now)
    expect(skewed.mark(for: "s1", now: now.addingTimeInterval(1))?.at == now, "A message stamped far from the app's clock is timed by its arrival")

    // Status line.
    func line(_ at: Date, tokens: Double = 50_000, size: Double = 1_000_000, five: Double = 40, apiMs: Double = 1_000, reset: Double = 1_893_520_800) -> BridgeMessage {
        BridgeMessage(kind: .statusline, home: "/Users/test/.claude/", sentAt: at, fields: [
            "session_id": .text("s1"), "session_name": .text("parser work"), "model.id": .text("claude-sonnet-5"),
            "context_window.total_input_tokens": .number(tokens), "context_window.context_window_size": .number(size),
            "rate_limits.five_hour.used_percentage": .number(five), "rate_limits.five_hour.resets_at": .number(reset),
            "cost.total_api_duration_ms": .number(apiMs)
        ])
    }
    var lines = SessionEvidenceStore()
    lines.ingest(line(now), receivedAt: now)
    var estimated = session(lastActive: now.addingTimeInterval(-2))
    estimated.gauges = [UsageGauge(id: "context", label: "Context", percentage: 25, detail: "50k / 200k", isEstimated: true)]
    let shown = lines.applied(to: estimated, now: now)
    expect(shown.contextGauge?.percentage == 5 && shown.contextGauge?.isEstimated == false && shown.gauges.filter { $0.id == "context" }.count == 1, "The status line's real window size replaces the estimated context meter")
    expect(shown.title == "parser work" && shown.model == "claude-sonnet-5", "The status line names the session and its model")
    expect(lines.lastHeard(home: "/Users/test/.claude", kind: .statusline) == now, "Messages are matched to a login however its folder is spelt")

    let account = ProviderAccount(providerID: "claude", id: "/Users/test/.claude", name: "personal", home: URL(fileURLWithPath: "/Users/test/.claude"))
    let reading = lines.rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: now)
    expect(reading.first?.id == "quota@/Users/test/.claude" && reading.first?.percentage == 40 && reading.first?.readAt == nil,
           "A session's first line becomes a meter, but with no time read: nothing shows its numbers are new")
    let endpointEarlier = UsageGauge(id: "quota", label: "Current Session", percentage: 12, detail: "", resetsAt: Date(timeIntervalSince1970: 1_893_520_800), windowLength: 18_000, readAt: now.addingTimeInterval(-600)).grouped(as: "personal", account: account.id)
    expect(lines.mergingRateLimits(into: ["claude": LiveUsage(gauges: [endpointEarlier])], accounts: [account], now: now)["claude"]?.gauges.map(\.percentage) == [12],
           "A first line never replaces a current endpoint reading, however recent the line")
    lines.ingest(line(now.addingTimeInterval(60)), receivedAt: now.addingTimeInterval(60))
    expect(lines.rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: now.addingTimeInterval(61)).first.map { $0.percentage == 40 && $0.readAt == nil } == true, "A redraw with the same numbers is not a new reading")
    lines.ingest(line(now.addingTimeInterval(120), apiMs: 2_000), receivedAt: now.addingTimeInterval(120))
    expect(lines.rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: now.addingTimeInterval(121)).first?.readAt == now.addingTimeInterval(120), "A redraw after a new response is a new reading, even with the same numbers")
    var unproven = lines
    unproven.ingest(line(now.addingTimeInterval(150), five: 44, apiMs: 2_000), receivedAt: now.addingTimeInterval(150))
    expect(unproven.rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: now.addingTimeInterval(151)).first.map { $0.percentage == 44 && $0.readAt == nil } == true,
           "Changed numbers with no response behind them are shown, but not as read now")
    lines.ingest(line(now.addingTimeInterval(180), five: 45, apiMs: 3_000), receivedAt: now.addingTimeInterval(180))
    expect(lines.rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: now.addingTimeInterval(181)).first.map { $0.percentage == 45 && $0.readAt == now.addingTimeInterval(180) } == true, "Changed numbers after a new response are a new reading")
    lines.ingest(line(now.addingTimeInterval(100), five: 10), receivedAt: now.addingTimeInterval(190))
    expect(lines.rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: now.addingTimeInterval(191)).first?.percentage == 45, "A late status line does not replace a newer reading")
    expect(lines.rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: Date(timeIntervalSince1970: 1_893_520_801)).isEmpty, "A reading past its reset is not offered")
    // Another session, idle for hours, redrawn: its line carries the limits of its own
    // last response, which are older than the reading held.
    func otherSession(_ message: BridgeMessage) -> BridgeMessage {
        BridgeMessage(kind: message.kind, home: message.home, sentAt: message.sentAt, fields: message.fields.merging(["session_id": .text("s-old")]) { _, new in new })
    }
    var redrawn = lines
    var otherLine = otherSession(line(now.addingTimeInterval(200), five: 20, apiMs: 900))
    redrawn.ingest(otherLine, receivedAt: now.addingTimeInterval(200))
    expect(redrawn.rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: now.addingTimeInterval(201)).first?.percentage == 45, "A redraw of another, older session does not replace the login's newer reading")
    otherLine = otherSession(line(now.addingTimeInterval(260), five: 47, apiMs: 1_900))
    redrawn.ingest(otherLine, receivedAt: now.addingTimeInterval(260))
    expect(redrawn.rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: now.addingTimeInterval(261)).first.map { $0.percentage == 47 && $0.readAt == now.addingTimeInterval(260) } == true, "Once that session has a new response, its numbers are the newest")

    let readAt = now.addingTimeInterval(180)
    let older = UsageGauge(id: "quota", label: "Current Session", percentage: 30, detail: "", resetsAt: Date(timeIntervalSince1970: 1_893_520_800), windowLength: 18_000, readAt: readAt.addingTimeInterval(-600)).grouped(as: "personal", account: account.id)
    let newer = UsageGauge(id: "quota", label: "Current Session", percentage: 50, detail: "", resetsAt: Date(timeIntervalSince1970: 1_893_520_800), windowLength: 18_000, readAt: readAt.addingTimeInterval(60)).grouped(as: "personal", account: account.id)
    let at = readAt.addingTimeInterval(70)
    expect(lines.mergingRateLimits(into: [:], accounts: [account], now: at)["claude"]?.gauges.first?.percentage == 45, "With nothing from the usage endpoint, the status line's meter is shown")
    expect(lines.mergingRateLimits(into: ["claude": LiveUsage(gauges: [older])], accounts: [account], now: at)["claude"]?.gauges.map(\.percentage) == [45], "An older endpoint reading is replaced by a newer status line one")
    expect(lines.mergingRateLimits(into: ["claude": LiveUsage(gauges: [newer])], accounts: [account], now: at)["claude"]?.gauges.map(\.percentage) == [50], "A newer endpoint reading is kept")
    let stale = LiveUsage(gauges: [older], stale: [account.id: StaleAccount(reason: "token expired", since: readAt.addingTimeInterval(-600))])
    expect(lines.mergingRateLimits(into: ["claude": stale], accounts: [account], now: at)["claude"]?.stale == nil, "A fresher status line reading clears the stale mark")
    expect(SessionEvidenceStore().mergingRateLimits(into: ["claude": LiveUsage(gauges: [older])], accounts: [account], now: at)["claude"]?.gauges == [older], "With no status line, live usage is untouched")

    // The scan with evidence and listing merged.
    var transcript = session(state: .idle, lastActive: now.addingTimeInterval(-600))
    transcript.isClosed = true
    var listed = AgentSession(id: "claude:s1", providerID: "claude", cwd: "/Users/test/work", lastActive: now, state: .working, model: nil, branch: nil, gauges: [], completionSignal: false, account: "personal")
    listed.isBackground = true
    var other = listed
    other = AgentSession(id: "claude:s9", providerID: "claude", cwd: "/Users/test/work", lastActive: now, state: .waiting, model: nil, branch: nil, gauges: [], completionSignal: false, account: "personal")
    other.isBackground = true
    other.attention = "permission prompt"
    let merged = SessionScanner.merged([transcript], listed: [listed, other])
    expect(merged.count == 2 && merged[0].state == .working && merged[0].isBackground && !merged[0].isClosed && merged[0].model == "claude-opus-5", "A listed background session keeps its transcript and takes the listing's state")
    expect(merged[1].attention == "permission prompt" && merged[1].state == .waiting, "A listed background session with no transcript is added as listed")
    let snapshot = DashboardSnapshot(sessions: merged, scannedAt: now, openSessionHorizon: 600)
    expect(snapshot.openSessions(for: "claude", now: now).count == 2, "Two background sessions in one folder are two rows")
    expect(SessionScanner.merged([transcript], listed: []) == [transcript], "With no listing the scan is unchanged")
}

// MARK: Agent list

@MainActor func runAgentListChecks() {
    let now = date("2030-01-01T12:00:00Z")
    guard let data = try? Data(contentsOf: fixtures.appendingPathComponent("claude/claude-agents-list.json")) else {
        expect(false, "The agent list fixture is readable")
        return
    }
    let rows = ClaudeAgentList.parse(data, account: "personal", now: now)
    let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    expect(rows.count == 5 && byID["claude:11111111-1111-4111-8111-111111111111"] == nil, "Only background sessions are listed; interactive ones are left to the scanner, and entries without an id are skipped")
    expect(byID["claude:22222222-2222-4222-8222-222222222222"]?.state == .working && byID["claude:22222222-2222-4222-8222-222222222222"]?.title == "refactor parser" && byID["claude:22222222-2222-4222-8222-222222222222"]?.processIdentifier == 4102, "A working background session is working, named, with its process")
    expect(byID["claude:33333333-3333-4333-8333-333333333333"]?.state == .waiting && byID["claude:33333333-3333-4333-8333-333333333333"]?.attention == "permission prompt", "A blocked background session waits, saying on what")
    let done = byID["claude:44444444-4444-4444-8444-444444444444"]
    expect(done?.state == .idle && done?.completionSignal == true && done?.runFailed == false && done?.lastActive == Date(timeIntervalSince1970: 1_893_456_180), "A done background session is finished, dated by its start")
    expect(byID["claude:job-failed"]?.runFailed == true && byID["claude:job-stopped"]?.completionSignal == false, "Failed and stopped background sessions are told apart; one without a session id goes by its job id")
    expect(rows.allSatisfy { $0.isBackground && $0.account == "personal" && $0.source == .terminal }, "Every row is a background session of its login")
    expect(ClaudeAgentList.parse(Data(#"{"error":"unknown command"}"#.utf8), account: "p").isEmpty && ClaudeAgentList.parse(Data("Usage: claude agents".utf8), account: "p").isEmpty, "An answer that is not the list, as from an old CLI, gives no rows")
    let oddPIDs = ClaudeAgentList.parse(Data(#"[{"kind":"background","id":"a","pid":1e20},{"kind":"background","id":"b","pid":12.5},{"kind":"background","id":"c","pid":-1e300}]"#.utf8), account: "p", now: now)
    expect(oddPIDs.count == 3 && oddPIDs.allSatisfy { $0.processIdentifier == nil }, "A pid out of range or not whole is no pid, and does not stop the app")

    // A background session seen working and then done finished between the two
    // listings, so its finished notice is raised.
    let busyEntry = Data(#"[{"kind":"background","id":"bg1","state":"working","startedAt":1893456000}]"#.utf8)
    let doneEntry = Data(#"[{"kind":"background","id":"bg1","state":"done","startedAt":1893456000}]"#.utf8)
    let firstListing = ClaudeAgentList.parse(busyEntry, account: "p", now: now)
    let secondListing = ClaudeAgentList.parse(doneEntry, account: "p", now: now.addingTimeInterval(30), previous: firstListing)
    expect(secondListing.first?.lastActive == now.addingTimeInterval(30), "A background session that finished between two listings is stamped when it was seen done")
    var backgroundTracker = CompletionTracker()
    _ = backgroundTracker.ingest(firstListing)
    expect(backgroundTracker.ingest(secondListing).map(\.kind) == [.finished], "Its finished notice is raised")
    let thirdListing = ClaudeAgentList.parse(doneEntry, account: "p", now: now.addingTimeInterval(60), previous: secondListing)
    expect(thirdListing.first?.lastActive == now.addingTimeInterval(30), "Seen done again, it keeps the time it was first seen done")

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("agentnotch-cli-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let bin = root.appendingPathComponent(".local/bin")
    try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
    let fake = bin.appendingPathComponent("claude")
    try? Data("#!/bin/sh\nif [ \"$1\" = slow ]; then sleep 5; fi\nprintf '[{\"kind\":\"background\",\"id\":\"%s\",\"state\":\"working\"}]' \"${CLAUDE_CONFIG_DIR:-unset}\"\n".utf8).write(to: fake)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    expect(ClaudeAgentList.findExecutable(home: root, environment: ["PATH": ""]) == fake, "The CLI is found where its installer puts it, without PATH")
    // A CLI installed system-wide on this Mac is found before PATH, which is right.
    let viaPath = ClaudeAgentList.findExecutable(home: root.appendingPathComponent("nobody"), environment: ["PATH": bin.path])?.path
    expect(viaPath == fake.path || ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"].contains(viaPath ?? ""), "PATH is the last place looked")
    expect(ClaudeAgentList.findExecutable(home: root.appendingPathComponent("nobody"), environment: ["PATH": ""]) == nil || ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"].contains(ClaudeAgentList.findExecutable(home: root.appendingPathComponent("nobody"), environment: ["PATH": ""])!.path), "With no CLI anywhere, none is found")

    let defaultHome = root.appendingPathComponent(".claude")
    let other = root.appendingPathComponent(".claude-work")
    let semaphore = DispatchSemaphore(value: 0)
    let results = Box<[Data?]>([])
    Task.detached {
        let a = await ClaudeAgentList.run(fake, arguments: ["agents"], home: defaultHome, defaultHome: defaultHome)
        let b = await ClaudeAgentList.run(fake, arguments: ["agents"], home: other, defaultHome: defaultHome)
        let started = Date()
        let c = await ClaudeAgentList.run(fake, arguments: ["slow"], home: other, defaultHome: defaultHome, timeout: 0.5)
        let d = Date().timeIntervalSince(started) < 3 ? c : Data("too slow".utf8)
        results.set([a, b, d])
        semaphore.signal()
    }
    _ = semaphore.wait(timeout: .now() + 15)
    let ran = results.get()
    expect(ran.count == 3 && ran[0].map { ClaudeAgentList.parse($0, account: "p").first?.id } == "claude:unset", "The default login runs without CLAUDE_CONFIG_DIR")
    expect(ran.count == 3 && ran[1].map { ClaudeAgentList.parse($0, account: "p").first?.id } == "claude:\(other.path)", "Another login runs with its own CLAUDE_CONFIG_DIR")
    expect(ran.count == 3 && ran[2] == nil, "A CLI that hangs is stopped at the timeout and gives nothing")

    // The listing of every login, as the background sessions timer runs it.
    let third = root.appendingPathComponent(".claude-third")
    let started = Box<Int>(0)
    let cut = blocking { () -> [AgentSession]? in
        await ClaudeAgentList.eachLogin([defaultHome, other, third]) { home in
            started.set(started.get() + 1)
            withUnsafeCurrentTask { $0?.cancel() }
            guard let data = await ClaudeAgentList.run(fake, arguments: ["agents"], home: home, defaultHome: defaultHome) else { return [] }
            return ClaudeAgentList.parse(data, account: "p")
        }
    }
    let whole = blocking { () -> [AgentSession]? in
        await ClaudeAgentList.eachLogin([defaultHome, other]) { home in
            guard let data = await ClaudeAgentList.run(fake, arguments: ["agents"], home: home, defaultHome: defaultHome) else { return [] }
            return ClaudeAgentList.parse(data, account: "p")
        }
    }
    expect(cut == nil && started.get() == 1,
           "Background sessions: once the listing is cancelled, the CLI is not started for the logins left, and nothing of the listing is shown")
    expect(whole?.map(\.id) == ["claude:unset", "claude:\(other.path)"], "Background sessions: a listing not cancelled runs the CLI for every login in turn")
}

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func set(_ new: Value) { lock.lock(); value = new; lock.unlock() }
    func get() -> Value { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: Settings

@MainActor func runIntegrationSettingsChecks() {
    let defaults = AppSettings().integrations
    expect(defaults.claudeStatusLine.isEmpty && defaults.claudeHooks.isEmpty && !defaults.claudeBackgroundSessions && !defaults.listens, "Every new source is off by default: no socket, no CLI run")
    let old = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"notices":{"spend":false}}"#.utf8))
    expect(old?.integrations == IntegrationSettings(), "An older settings file reads with every new source off")
    expect(!defaults.claudeUsageRequest && AppSettings().usageRequestsOff == ["claude"], "Asking Anthropic for Claude usage is off by default, so Claude is not asked")
    let asking = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"integrations":{"claudeUsageRequest":true}}"#.utf8))
    expect(asking?.integrations.claudeUsageRequest == true && asking?.usageRequestsOff.isEmpty == true, "Turned on in the file, Claude is asked like the others")
    let askingSaved = asking.flatMap { try? JSONEncoder().encode($0) }.flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
    expect(askingSaved?.integrations.claudeUsageRequest == true, "The choice is written back to the file")
    let askingBroken = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"integrations":{"claudeUsageRequest":"yes"}}"#.utf8))
    expect(askingBroken?.usageRequestsOff == ["claude"], "A value that is not true or false leaves the usage request off")
    let broken = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"integrations":{"claudeHooks":7,"claudeBackgroundSessions":true}}"#.utf8))
    expect(broken?.integrations.claudeHooks.isEmpty == true && broken?.integrations.claudeBackgroundSessions == true, "One bad value in the new section does not lose the others")
    // One bad member of a login list, through an unrelated save and a relaunch.
    let mixedText = #"{"integrations":{"claudeHooks":["/Users/test/.claude-a",null,7,{"x":[1]},["/Users/test/.claude-c"],"/Users/test/.claude-b"],"claudeStatusLine":[null,"/Users/test/.claude-a"]}}"#
    let mixed = try? JSONDecoder().decode(AppSettings.self, from: Data(mixedText.utf8))
    expect(mixed?.integrations.claudeHooks == ["/Users/test/.claude-a", "/Users/test/.claude-b"] && mixed?.integrations.claudeStatusLine == ["/Users/test/.claude-a"],
           "A login list with a member that is not text keeps the logins beside it")
    var mixedEdited = mixed ?? AppSettings()
    mixedEdited.notices.sound.toggle()
    let mixedAgain = (try? JSONEncoder().encode(mixedEdited)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
    expect(mixedAgain?.integrations.claudeHooks == ["/Users/test/.claude-a", "/Users/test/.claude-b"] && mixedAgain?.integrations.claudeStatusLine == ["/Users/test/.claude-a"],
           "Those logins are still there after an unrelated change is saved and read back")
    let noList = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"integrations":{"claudeHooks":"/Users/test/.claude-a","claudeStatusLine":{"a":1}}}"#.utf8))
    expect(noList?.integrations.claudeHooks.isEmpty == true && noList?.integrations.claudeStatusLine.isEmpty == true, "A login list that is no list at all reads as none")
    var on = IntegrationSettings()
    let partHome = testLogin("parts")
    on.set(.hooks, home: partHome, on: true)
    let reloaded = (try? JSONEncoder().encode(AppSettings.with(on))).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
    expect(on.listens && on.isOn(.hooks, home: partHome) && !on.isOn(.statusLine, home: partHome) && reloaded?.integrations == on, "A part turned on for a login is kept, and survives a save")
    runLoginSpellingChecks()
    runSettingsKeeperChecks()
    runAnsweringChecks()
}

/// One login, however its folder is spelled, is one entry: settings, the answering
/// record, the broker and the helper all go through `Bridge.loginFolder`.
@MainActor func runLoginSpellingChecks() {
    let login = testLogin("spelled")
    let parent = (login as NSString).deletingLastPathComponent, name = (login as NSString).lastPathComponent
    let spellings = [login, login + "/", parent + "//" + name, parent + "/./" + name + "/"]
    let saved = #"{"integrations":{"claudeHooks":["\#(login)/","\#(parent)//\#(name)","\#(login)"]}}"#
    let loaded = (try? JSONDecoder().decode(AppSettings.self, from: Data(saved.utf8)))?.integrations
    expect(loaded?.claudeHooks == [login], "A settings file naming one login three ways loads as one login")
    expect(spellings.allSatisfy { loaded?.isOn(.hooks, home: $0) == true }, "The events read as on for every spelling of the login")
    var off = loaded ?? IntegrationSettings()
    off.set(.hooks, home: login + "/", on: false)
    expect(off.claudeHooks.isEmpty && spellings.allSatisfy { !off.isOn(.hooks, home: $0) }, "Turning them off with one spelling turns them off for all of them")
    var inserted = IntegrationSettings()
    inserted.set(.hooks, home: login + "/", on: true)
    inserted.set(.hooks, home: parent + "/./" + name, on: true)
    expect(inserted.claudeHooks == [Bridge.loginFolder(login)], "A login turned on twice, through two spellings of its folder, is kept in its one spelling")

    // The answering record: one entry per login, whatever spelling turned it on.
    var record = AnsweringRecord()
    for spelling in spellings { record.add(spelling) }
    expect(record.answering.count == 1 && spellings.allSatisfy { AnsweringRecord.lists(record.answering, home: $0) },
           "Answering turned on through every spelling of a login is one entry, and on for each spelling")
    var stopped = record
    stopped.remove(login + "/")
    expect(stopped.answering.isEmpty && spellings.allSatisfy { !AnsweringRecord.lists(stopped.answering, home: $0) },
           "Stopping it through one spelling takes it out for all of them")

    // The broker holds a request exactly when the record lists the login.
    if let request = BridgeRequest.decode(Data(#"{"v":1,"kind":"hook","home":"\#(login)/","sentAt":1,"reply":true,"id":"x","fields":{"session_id":"s"},"request":{"kind":"permission","tool":"Bash","input":{"command":"ls"},"folder":"/w","complete":true}}"#.utf8)) {
        let approval = ApprovalRequest(request, receivedAt: .now)
        expect(ApprovalGate.shouldHold(approval, answering: record.answering, front: .elsewhere) && !ApprovalGate.shouldHold(approval, answering: stopped.answering, front: .elsewhere),
               "A request from the login spelled another way is held while the record lists it, and not once it does not")
    } else {
        expect(false, "A test request decodes")
    }

    // A login reached through a link is the folder it links to.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agentnotch-login-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let real = folder.appendingPathComponent("real-claude"), link = folder.appendingPathComponent("linked-claude")
    try? FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    var linked = AnsweringRecord()
    linked.add(link.path)
    expect(linked.folders == [Bridge.loginFolder(real.path)] && AnsweringRecord.lists(linked.answering, home: real.path) && AnsweringRecord.lists(linked.answering, home: link.path),
           "A login turned on through a link is kept as the folder it links to, and is on through either")
    linked.remove(real.path)
    expect(linked.answering.isEmpty, "Stopping it through the folder itself takes out the entry made through the link")

    runLoginMoveChecks()

    // Stop answering pressed while a Turn on waits.
    let stops = AnsweringStops()
    let ticket = stops.ticket
    stops.stop()
    expect(!stops.mayTurnOn(ticket) && stops.mayTurnOn(stops.ticket), "A Turn on that began before a stop may not turn answering on; one begun after it may")
}

/// The settings file against the app's own copy (`SettingsKeeper`), on temporary
/// folders. The file wins: what the app has not saved gives way to a change made in the
/// file, except a switch flipped here (Turn on, Turn off and Repair of the status line
/// and events, and the keep-awake, outage and automatic-ending switches), which is put
/// back one entry at a time. Answering is not in this file at all
/// (`runAnsweringChecks`).
@MainActor func runSettingsKeeperChecks() {
    let fm = FileManager.default
    let login = testLogin("keeper")
    var stores = 0
    var cleanups: [SettingsStore] = []
    defer { cleanups.forEach { try? fm.removeItem(at: $0.directory) } }
    func store(_ settings: AppSettings?) -> SettingsStore {
        stores += 1
        let store = SettingsStore(directory: fm.temporaryDirectory.appendingPathComponent("agentnotch-keeper-\(UUID().uuidString)-\(stores)"))
        try? fm.createDirectory(at: store.directory, withIntermediateDirectories: true)
        if let settings { disk(store, settings) }
        cleanups.append(store)
        return store
    }
    func disk(_ store: SettingsStore, _ settings: AppSettings) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        try? encoder.encode(settings).write(to: store.settingsURL)
    }
    func onDisk(_ store: SettingsStore) -> AppSettings? { store.read().settings }

    // An edit in the app cannot add a login to a list; only a finished Turn on does.
    let off = store(AppSettings())
    let offKeeper = SettingsKeeper(store: off)
    var sneaky = offKeeper.settings
    sneaky.integrations.claudeHooks.insert(login)
    offKeeper.edit(sneaky)
    expect(offKeeper.settings.integrations.claudeHooks.isEmpty && !offKeeper.needsSave, "An edit other than Turn on adds no login to any list")

    // Two logins with the events on; one taken out in the file, the other turned off
    // here before a reload. Each list is changed one entry at a time.
    let second = testLogin("keeper-b")
    var both = AppSettings()
    both.integrations.set(.hooks, home: login, on: true)
    both.integrations.set(.hooks, home: second, on: true)
    var withoutSecond = both
    withoutSecond.integrations.set(.hooks, home: second, on: false)
    let hookPair = store(both)
    let hookKeeper = SettingsKeeper(store: hookPair)
    disk(hookPair, withoutSecond)
    hookKeeper.finished(.hooks, .turnOff, login: .init(home: login), ticket: hookKeeper.stops.ticket)
    hookKeeper.save()
    expect(onDisk(hookPair)?.integrations.claudeHooks.isEmpty == true && hookKeeper.settings.integrations.claudeHooks.isEmpty,
           "For the events list, a login taken out in the file stays out when another is turned off here")

    // A provider set up in the file and in Settings at once: the file's entry stays, and
    // the change in Settings is dropped and said so.
    let fresh = store(AppSettings())
    let freshKeeper = SettingsKeeper(store: fresh)
    var toggled = freshKeeper.settings
    toggled.update("claude") { $0.sources.remove(.terminal) }
    freshKeeper.edit(toggled)
    var handAdded = AppSettings()
    handAdded.update("claude") { $0.extraHomes = ["/Users/test/.claude-extra"] }
    disk(fresh, handAdded)
    freshKeeper.save()
    expect(onDisk(fresh)?.provider("claude").extraHomes == ["/Users/test/.claude-extra"] && freshKeeper.settings.provider("claude").extraHomes == ["/Users/test/.claude-extra"]
           && freshKeeper.settings.provider("claude").sources.contains(.terminal) && freshKeeper.notice != nil,
           "A provider set up in the file by hand and in Settings before a reload: the hand-added entry stays, and the change in Settings is reported as not saved")
    var later = freshKeeper.settings
    later.notices.sound = true
    freshKeeper.edit(later)
    expect(freshKeeper.notice == nil, "The next change in Settings clears that line")
    let reloading = store(AppSettings())
    let reloadingKeeper = SettingsKeeper(store: reloading)
    reloadingKeeper.edit(toggled)
    disk(reloading, handAdded)
    reloadingKeeper.reload()
    expect(reloadingKeeper.settings.provider("claude").extraHomes == ["/Users/test/.claude-extra"] && reloadingKeeper.settings.provider("claude").sources.contains(.terminal)
           && reloadingKeeper.notice != nil && !reloadingKeeper.needsSave,
           "The same when the reload comes before the save")

    // The file written again with the same values in another layout: nothing was
    // changed there, so a change waiting in the window is saved, with no line.
    let relaid = store(AppSettings())
    let relaidKeeper = SettingsKeeper(store: relaid)
    var louder = relaidKeeper.settings
    louder.notices.sound = true
    relaidKeeper.edit(louder)
    let compact = JSONEncoder()
    compact.outputFormatting = [.sortedKeys]
    try? compact.encode(AppSettings()).write(to: relaid.settingsURL)
    relaidKeeper.save()
    expect(onDisk(relaid)?.notices.sound == true && relaidKeeper.notice == nil, "A file saved again with the same values in another layout does not drop a change waiting in the window")

    // Launched on a half-edited file, the Dock mirror sets a width, then the file is
    // repaired with Dock matching off: the file's width stays.
    let repaired = store(nil)
    try? Data("{ \"notch\": ".utf8).write(to: repaired.settingsURL)
    let repairKeeper = SettingsKeeper(store: repaired)
    var mirrored = repairKeeper.settings
    mirrored.notch.width = 47
    repairKeeper.edit(mirrored, automatic: true)
    var mended = AppSettings()
    mended.notch.followDock = false
    mended.notch.width = 90
    disk(repaired, mended)
    repairKeeper.save()
    expect(onDisk(repaired)?.notch.width == 90 && onDisk(repaired)?.notch.followDock == false && repairKeeper.settings.notch.width == 90 && repairKeeper.notice == nil,
           "A width mirrored from the Dock while the file was half edited gives way to the repaired file, without a word")

    // Other switches turned off in the app, with the file changed on disk before the
    // save: a reload, and a save that finds the file changed, both keep them off.
    var allOn = AppSettings()
    allOn.extras.keepAwake = true
    allOn.extras.outageBadges = true
    allOn.apps.endLingeringProcesses = true
    allOn.integrations.set(.hooks, home: login, on: true)
    allOn.integrations.set(.statusLine, home: login, on: true)
    let switches = store(allOn)
    let switchKeeper = SettingsKeeper(store: switches)
    var turnedOff = switchKeeper.settings
    turnedOff.extras.keepAwake = false
    turnedOff.extras.outageBadges = false
    turnedOff.apps.endLingeringProcesses = false
    switchKeeper.edit(turnedOff)
    switchKeeper.finished(.hooks, .turnOff, login: .init(home: login), ticket: switchKeeper.stops.ticket)
    switchKeeper.finished(.statusLine, .turnOff, login: .init(home: login), ticket: switchKeeper.stops.ticket)
    var elsewhere = allOn
    elsewhere.notch.width = 100
    disk(switches, elsewhere)
    switchKeeper.reload()
    func allOff(_ settings: AppSettings?) -> Bool {
        guard let settings else { return false }
        return !settings.extras.keepAwake && !settings.extras.outageBadges && !settings.apps.endLingeringProcesses
            && settings.integrations.claudeHooks.isEmpty && settings.integrations.claudeStatusLine.isEmpty
    }
    expect(allOff(switchKeeper.settings) && switchKeeper.settings.notch.width == 100 && switchKeeper.notice == nil,
           "Switches turned off in the app and not saved yet stay off through a reload, which brings the file's other change in")
    var elsewhereAgain = elsewhere
    elsewhereAgain.notices.waiting = false
    disk(switches, elsewhereAgain)
    switchKeeper.save()
    expect(allOff(onDisk(switches)) && onDisk(switches)?.notch.width == 100 && onDisk(switches)?.notices.waiting == false,
           "A save that finds the file changed takes the file, and puts the switches turned off here back on top")

    // Reset all settings with the file changed meanwhile, a login added there: the file
    // is read first, so every switch and list is off, that login's included, and every
    // other setting is back to its default.
    var everything = allOn
    everything.notices.sound = true
    let resetting = store(everything)
    let resetKeeper = SettingsKeeper(store: resetting)
    let addedOnDisk = testLogin("keeper-added")
    var widened = everything
    widened.notch.width = 100
    widened.integrations.set(.hooks, home: addedOnDisk, on: true)
    disk(resetting, widened)
    resetKeeper.reset()
    resetKeeper.save()
    let afterReset = onDisk(resetting)
    expect(allOff(afterReset) && afterReset?.notch.width == AppSettings().notch.width && afterReset?.notices.sound == false && !resetKeeper.needsSave,
           "Reset all settings reads the file first: every switch and list off, a login added there since included, and the rest back to defaults")

    // A switch flipped and flipped back here, then turned off in the file: off stays.
    let flipped = store(allOn)
    let flipKeeper = SettingsKeeper(store: flipped)
    var flip = flipKeeper.settings
    flip.extras.keepAwake = false
    flipKeeper.edit(flip)
    flip.extras.keepAwake = true
    flipKeeper.edit(flip)
    var offByHand = allOn
    offByHand.extras.keepAwake = false
    disk(flipped, offByHand)
    flipKeeper.save()
    flipKeeper.reload()
    expect(onDisk(flipped)?.extras.keepAwake == false && !flipKeeper.settings.extras.keepAwake,
           "A switch turned off and on again here, and off in the file meanwhile, stays off")

    runPendingSwitchChecks(login: login, store: store, disk: disk, onDisk: onDisk)
    runUnsavedChecks(store: store, disk: disk, onDisk: onDisk)
}

/// A switch flipped here waits only until the file agrees with it. Once a read of the
/// file shows the value it wants, the file alone decides, so a later hand edit the
/// other way stands: through a reload, or through a save that finds the file changed.
@MainActor private func runPendingSwitchChecks(
    login: String,
    store: (AppSettings?) -> SettingsStore,
    disk: (SettingsStore, AppSettings) -> Void,
    onDisk: (SettingsStore) -> AppSettings?
) {
    var endingOn = AppSettings()
    endingOn.apps.endLingeringProcesses = true
    var awake = AppSettings()
    awake.extras.keepAwake = true
    var listsOn = AppSettings()
    listsOn.integrations.set(.hooks, home: login, on: true)

    // The reviewer's case: on here while the file is turned on too, later off in the
    // file. Once through a reload, once through a save.
    for viaSave in [false, true] {
        let file = store(AppSettings())
        let keeper = SettingsKeeper(store: file)
        var on = keeper.settings
        on.apps.endLingeringProcesses = true
        keeper.edit(on)
        disk(file, endingOn)
        if viaSave { keeper.save() } else { keeper.reload() }
        disk(file, AppSettings())
        keeper.reload()
        keeper.save()
        expect(!keeper.settings.apps.endLingeringProcesses && onDisk(file)?.apps.endLingeringProcesses == false && !keeper.needsSave,
               "A switch turned on here while the file was turned on too, then off in the file, stays off (\(viaSave ? "the save" : "a reload") saw the file agree)")
    }

    // The other way: off here while the file is turned off too, later on in the file.
    let sleepy = store(awake)
    let sleepyKeeper = SettingsKeeper(store: sleepy)
    var off = sleepyKeeper.settings
    off.extras.keepAwake = false
    sleepyKeeper.edit(off)
    disk(sleepy, AppSettings())
    sleepyKeeper.reload()
    disk(sleepy, awake)
    sleepyKeeper.reload()
    sleepyKeeper.save()
    expect(sleepyKeeper.settings.extras.keepAwake && onDisk(sleepy)?.extras.keepAwake == true,
           "A switch turned off here while the file was turned off too, then on in the file, stays on")

    // A login list: Turn on here while the file turns it on too, later off in the file.
    let lists = store(AppSettings())
    let listKeeper = SettingsKeeper(store: lists)
    listKeeper.finished(.hooks, .turnOn, login: .init(home: login), ticket: listKeeper.stops.ticket)
    disk(lists, listsOn)
    listKeeper.reload()
    disk(lists, AppSettings())
    listKeeper.reload()
    listKeeper.save()
    expect(listKeeper.settings.integrations.claudeHooks.isEmpty && onDisk(lists)?.integrations.claudeHooks.isEmpty == true,
           "A login turned on here while the file turned it on too, then taken out in the file, stays out")

    // And Turn off here while the file takes it out too, later back in the file.
    let relisted = store(listsOn)
    let relistKeeper = SettingsKeeper(store: relisted)
    relistKeeper.finished(.hooks, .turnOff, login: .init(home: login), ticket: relistKeeper.stops.ticket)
    disk(relisted, AppSettings())
    relistKeeper.reload()
    disk(relisted, listsOn)
    relistKeeper.reload()
    relistKeeper.save()
    expect(relistKeeper.settings.integrations.isOn(.hooks, home: login) && onDisk(relisted)?.integrations.isOn(.hooks, home: login) == true,
           "A login turned off here while the file took it out too, then put back in the file, stays in")
}

/// A change that could not be saved is said at once, and what a restart would lose is
/// known, so the app can ask before it quits. Automatic ending turned off is also kept
/// in the answering record, so it stays off after a restart while that record can be
/// written.
@MainActor private func runUnsavedChecks(
    store: (AppSettings?) -> SettingsStore,
    disk: (SettingsStore, AppSettings) -> Void,
    onDisk: (SettingsStore) -> AppSettings?
) {
    let fm = FileManager.default
    let halfEdited = Data("{ \"apps\": ".utf8)
    var endingOn = AppSettings()
    endingOn.apps.endLingeringProcesses = true
    endingOn.extras.keepAwake = true

    // A failed save names itself as a change not saved; a clean read clears it.
    let failing = store(AppSettings())
    let failingKeeper = SettingsKeeper(store: failing)
    try? halfEdited.write(to: failing.settingsURL)
    var louder = failingKeeper.settings
    louder.notices.sound = true
    failingKeeper.edit(louder)
    failingKeeper.save()
    let failedLine = failingKeeper.problem
    var mended = AppSettings()
    mended.notch.width = 70
    disk(failing, mended)
    failingKeeper.reload()
    let afterMend = failingKeeper.problem
    expect(failedLine?.hasPrefix("Your last change was not saved.") == true && afterMend == nil && failingKeeper.settings.notch.width == 70 && !failingKeeper.needsSave,
           "A save that fails says the last change was not saved, and a clean read of the mended file clears it, with the file's values")

    // A warning from a file that could not be read, with nothing changed here, goes once
    // the file reads cleanly again.
    let stale = store(AppSettings())
    let staleKeeper = SettingsKeeper(store: stale)
    let good = fm.contents(atPath: stale.settingsURL.path) ?? Data()
    try? halfEdited.write(to: stale.settingsURL)
    staleKeeper.reload()
    let whileBroken = staleKeeper.problem
    try? good.write(to: stale.settingsURL)
    staleKeeper.reload()
    expect(whileBroken != nil && staleKeeper.problem == nil, "A warning that settings.json could not be read is cleared by a clean read of it")

    // Off while settings.json cannot be written, the record can: kept off after a
    // restart, so quitting loses nothing.
    let durable = store(endingOn)
    let durableKeeper = SettingsKeeper(store: durable)
    try? halfEdited.write(to: durable.settingsURL)
    var endingOff = durableKeeper.settings
    endingOff.apps.endLingeringProcesses = false
    durableKeeper.edit(endingOff)
    durableKeeper.flush()
    let lostAtQuit = durableKeeper.unsavedChanges
    disk(durable, endingOn)
    let relaunched = SettingsKeeper(store: durable)
    expect(lostAtQuit.isEmpty && !relaunched.settings.apps.endLingeringProcesses && durable.readAnsweringRecord()?.endingOff == true,
           "Automatic ending turned off while settings.json cannot be written stays off after a restart, by the answering record, so quitting loses nothing")
    var byHand = endingOn
    byHand.notch.width = 70
    disk(durable, byHand)
    relaunched.reload()
    expect(!relaunched.settings.apps.endLingeringProcesses && relaunched.settings.notch.width == 70,
           "While the record says so it stays off, also when settings.json is turned on by hand")
    var endingBack = relaunched.settings
    endingBack.apps.endLingeringProcesses = true
    relaunched.edit(endingBack)
    relaunched.save()
    expect(SettingsKeeper(store: durable).settings.apps.endLingeringProcesses && durable.readAnsweringRecord()?.endingOff == false,
           "Turned on again in Settings, it is on, also after a restart")

    // Nothing can be written: what a restart would lose is named, so the app asks.
    let locked = store(endingOn)
    let lockedKeeper = SettingsKeeper(store: locked)
    try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.directory.path)
    var lockedOff = lockedKeeper.settings
    lockedOff.apps.endLingeringProcesses = false
    lockedOff.extras.keepAwake = false
    lockedKeeper.edit(lockedOff)
    lockedKeeper.save()
    let lockedLine = lockedKeeper.problem
    lockedKeeper.flush()
    let lostLocked = lockedKeeper.unsavedChanges
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.directory.path)
    expect(lockedLine?.hasPrefix("Your last change was not saved.") == true && !lockedKeeper.settings.apps.endLingeringProcesses
           && lostLocked.contains("End Claude processes left behind by an editor: off") && lostLocked.contains("Keep the Mac awake while a session is working: off"),
           "Automatic ending and keep-awake turned off with nothing writable: each named as lost on quit, after the retry")
    lockedKeeper.flush()
    expect(lockedKeeper.unsavedChanges.isEmpty && lockedKeeper.problem == nil && locked.readAnsweringRecord()?.endingOff == true && onDisk(locked)?.apps.endLingeringProcesses == false,
           "Once the folder can be written again, the retry at quit saves both files and leaves nothing to ask about")
}

/// A login folder that changes on disk after answering was turned on for it. Every
/// question is asked at the moment of use, by the one rule the broker and Settings
/// share (`AnsweringRecord.lists`): an entry lists a login only while it is that folder,
/// spelled as the folder's own path now, so a link made later never carries answering
/// from one folder to another.
@MainActor func runLoginMoveChecks() {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent("agentnotch-moves-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: folder) }
    func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
    func request(from home: String) -> ApprovalRequest? {
        let line = #"{"v":1,"kind":"hook","home":"\#(home)","sentAt":1,"reply":true,"id":"m","fields":{"session_id":"s"},"request":{"kind":"permission","tool":"Bash","input":{"command":"ls"},"folder":"/w","complete":true}}"#
        return BridgeRequest.decode(Data(line.utf8)).map { ApprovalRequest($0, receivedAt: .now) }
    }
    func held(_ record: AnsweringRecord, from home: String) -> Bool {
        request(from: home).map { ApprovalGate.shouldHold($0, answering: record.answering, front: .elsewhere) } ?? false
    }
    func lists(_ record: AnsweringRecord, _ home: String) -> Bool { AnsweringRecord.lists(record.answering, home: home) }

    // Moved, with a link left behind at the old path for old scripts.
    try? fm.createDirectory(atPath: path("a"), withIntermediateDirectories: true)
    var moved = AnsweringRecord()
    moved.add(path("a"))
    try? fm.moveItem(atPath: path("a"), toPath: path("b"))
    try? fm.createSymbolicLink(atPath: path("a"), withDestinationPath: path("b"))
    expect(!lists(moved, path("a")) && !lists(moved, path("b")) && !held(moved, from: path("a")) && !held(moved, from: path("b")),
           "A login moved away and left behind as a link is answered through neither path until Turn on, and Settings and the broker agree")
    var offThroughFolder = moved
    offThroughFolder.remove(path("b"))
    var offThroughLink = moved
    offThroughLink.remove(path("a"))
    expect(offThroughFolder.answering.isEmpty && offThroughLink.answering.isEmpty,
           "Stopping it through the folder or the link takes out the entry saved before the link was there")
    var again = moved
    again.add(path("a"))
    expect(again.answering.count == 1 && lists(again, path("a")) && lists(again, path("b")) && held(again, from: path("a")),
           "Turn on again through the link answers for it, with one entry")

    // A link taken away after answering was turned on through it: the entry is the
    // folder it pointed to, which still answers; the link's path no longer does.
    try? fm.createDirectory(atPath: path("c"), withIntermediateDirectories: true)
    try? fm.createSymbolicLink(atPath: path("d"), withDestinationPath: path("c"))
    var unlinked = AnsweringRecord()
    unlinked.add(path("d"))
    try? fm.removeItem(atPath: path("d"))
    expect(lists(unlinked, path("c")) && held(unlinked, from: path("c")) && !lists(unlinked, path("d")) && !held(unlinked, from: path("d")),
           "With the link gone, the folder it led to still answers and the link's old path does not")
    try? fm.createDirectory(atPath: path("d"), withIntermediateDirectories: true)
    expect(!lists(unlinked, path("d")) && !held(unlinked, from: path("d")),
           "A new folder made where the link was is another login, and does not answer")

    // The folder renamed away, with nothing left at its old path: the entry matches
    // nothing, not even its own spelling, and Settings can still take it out.
    try? fm.createDirectory(atPath: path("e"), withIntermediateDirectories: true)
    var renamed = AnsweringRecord()
    renamed.add(path("e"))
    let saved = renamed.answering
    try? fm.moveItem(atPath: path("e"), toPath: path("f"))
    expect(!lists(renamed, path("e")) && !lists(renamed, path("f")) && !held(renamed, from: path("e")) && !held(renamed, from: path("f")),
           "A login folder renamed away answers for nothing: not its old path, not its new one")
    expect(Set(AnsweringRecord.unmatched(renamed.answering, homes: [path("f"), path("c")])) == saved && AnsweringRecord.unmatched(unlinked.answering, homes: [path("c")]).isEmpty,
           "Settings lists an entry whose folder is gone, and only that one, so it can still be taken out")
    renamed.remove(saved.first?.folder ?? "")
    expect(renamed.answering.isEmpty, "Taking out the listed entry by its own path removes it")

    // The folder moved aside and another one put at its very path: the entry is for
    // the folder turned on, not for the path.
    try? fm.createDirectory(atPath: path("g"), withIntermediateDirectories: true)
    var replaced = AnsweringRecord()
    replaced.add(path("g"))
    let firstG = replaced.answering
    try? fm.moveItem(atPath: path("g"), toPath: path("g-aside"))
    try? fm.createDirectory(atPath: path("g"), withIntermediateDirectories: true)
    expect(!lists(replaced, path("g")) && !held(replaced, from: path("g")) && !lists(replaced, path("g-aside"))
           && Set(AnsweringRecord.unmatched(replaced.answering, homes: [path("g")])) == firstG,
           "A login folder moved aside and another folder put at its path is answered through neither, and Settings lists the entry so it can be taken out")
    var again2 = replaced
    again2.add(path("g"))
    expect(again2.answering.count == 1 && lists(again2, path("g")) && again2.answering != firstG,
           "Turn on for the folder now at that path replaces the entry with one for it")
    try? fm.moveItem(atPath: path("g"), toPath: path("g-new"))
    try? fm.moveItem(atPath: path("g-aside"), toPath: path("g"))
    expect(lists(replaced, path("g")) && held(replaced, from: path("g")) && !lists(again2, path("g")),
           "The first folder put back at its path, the same folder on disk, is answered by its own entry again, and not by the other's")
}

extension AppSettings {
    static func with(_ integrations: IntegrationSettings) -> AppSettings {
        var settings = AppSettings()
        settings.integrations = integrations
        return settings
    }
}

// MARK: Installer round trips

/// Settings files generated from a fixed seed, each put through the installer the way
/// a person would: each part turned on, turned on again, then off again, sometimes
/// with an edit of their own in between. What must hold for every one:
/// - A refusal comes before anything is written: the file is as it was, no copy made.
/// - Turning a part on twice is the same as once.
/// - Every part on and then off gives back the file byte for byte, copy removed.
/// - An edit of the person's own made meanwhile is kept when the parts go, also one
///   that only changes a value or a key from one spelling of an accented letter to
///   the other, which Swift's `==` cannot see but Claude Code reads as different.
@MainActor func runInstallerRoundTripChecks() {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent("agentnotch-roundtrip-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: folder) }
    let bridge = "/Applications/Agent Notch.app/Contents/Helpers/agentnotch-bridge"
    var random = SeededRandom(seed: 0x5E77_1295)
    func pick<T>(_ items: [T]) -> T { items.randomElement(using: &random)! }

    let strings = [#""opus""#, #""caf\u00e9""#, #""a\/b""#, #""q\"x""#, #""\ud83d\ude00 ok""#, #""tab\there""#, #""""#, #""\u0000""#]
    let numbers = ["0", "-0", "1.50", "1e5", "-2.5E-3", "12345678901234567890", "3.0", "-7"]
    let hookValues = [
        "{}",
        #"{"Stop": []}"#,
        #"{"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}"#,
        #"{"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "~/guard.sh"}]}], "Notification": []}"#,
        #"{"SessionStart": [{"hooks": []}], "PermissionRequest": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "~/ask.sh"}]}]}"#,
        "[]"
    ]
    let statusLines = [
        #"{"type": "command", "command": "~/bin/line.sh", "padding": 1}"#,
        #"{"command": "echo hi"}"#,
        #"{"padding": 0, "type": "command", "command": "x\ny", "refreshInterval": 5}"#,
        #"{"type": "command"}"#,
        #"{"type": "command", "command": ""}"#,
        #"{"type": "static", "command": "x"}"#,
        #""~/bin/line.sh""#,
        "null"
    ]
    // An accented key and value, as `é` in one code point; the edit step changes
    // one of them to `e` and a combining accent, which Swift's == calls the same.
    let accentKey = "caf\u{E9}", accentKeyOther = "cafe\u{301}", accentValueOther = "re\u{301}sume\u{301}"
    func value(_ key: String) -> String {
        switch key {
        case "model": pick(strings)
        case "ratio": pick(numbers)
        case "hooks": pick(hookValues)
        case "statusLine": pick(statusLines)
        case "permissions": pick([#"{"allow": ["Bash(ls)"], "deny": []}"#, #"{"allow":[]}"#])
        case accentKey: pick(["\"r\u{E9}sum\u{E9}\"", #""r\u00e9sum\u00e9""#])
        default: pick(["{}", #"{"a@b": true}"#, "[1, 2.0, null, false]", "true"])
        }
    }
    /// A file as a person or an editor might have written it: any key order, any
    /// spacing, line ends of either kind, and sometimes a key written twice.
    func document() -> String {
        var keys = ["model", "ratio", "hooks", "statusLine", "permissions", "enabledPlugins", accentKey].filter { _ in Bool.random(using: &random) }.shuffled(using: &random)
        if Int.random(in: 0..<8, using: &random) == 0, let doubled = keys.randomElement(using: &random) { keys.append(doubled) }
        let newline = pick(["\n", "\r\n", ""])
        let indent = newline.isEmpty ? "" : pick(["  ", "\t", "    ", ""])
        let colon = pick([": ", ":", " : "])
        let pairs = keys.map { "\(indent)\"\($0)\"\(colon)\(value($0))" }
        let body = pairs.isEmpty ? "{}" : "{" + newline + pairs.joined(separator: "," + newline) + newline + "}"
        return pick(["", " ", "\n"]) + body + pick(["", "\n", "\r\n", "  \n"])
    }

    var homes = 0
    var refusals: [String: Int] = [:]
    var roundTrips = 0, edits = 0, valueFlips = 0, keyFlips = 0
    var problems: [String] = []
    for _ in 0..<400 {
        homes += 1
        let home = folder.appendingPathComponent("login-\(homes)")
        try? fm.createDirectory(at: home, withIntermediateDirectories: true)
        let file = ClaudeIntegration.settingsURL(home: home)
        let original = Data(document().utf8)
        try? original.write(to: file)
        func contents() -> Data? { fm.contents(atPath: file.path) }
        func copies() -> [String] { ((try? fm.contentsOfDirectory(atPath: home.path)) ?? []).filter { $0.contains(ClaudeIntegration.backupSuffix) }.sorted() }
        func fail(_ what: String) { problems.append("\(what): \(String(decoding: original, as: UTF8.self).debugDescription)") }

        let parts = [ClaudeIntegration.Part.statusLine, .hooks, .answering].filter { _ in Bool.random(using: &random) }.shuffled(using: &random)
        var installed: [ClaudeIntegration.Part] = []
        for part in parts {
            let before = contents(), copiesBefore = copies()
            do {
                let plan = try ClaudeIntegration.installPlan(part, home: home, bridge: bridge, version: ClaudeIntegration.Version(2, 1, 284))
                try ClaudeIntegration.apply(plan)
                installed.append(part)
                let after = contents()
                let again = try ClaudeIntegration.installPlan(part, home: home, bridge: bridge, version: ClaudeIntegration.Version(2, 1, 284))
                if !again.changesNothing || contents() != after { fail("turning \(part) on twice changed the file") }
            } catch {
                let reason = (error as? ClaudeIntegration.Refusal).map { refusal in
                    if case .duplicateKey = refusal { return "duplicateKey" }
                    if case .unexpectedShape = refusal { return "unexpectedShape" }
                    return "other"
                } ?? "not a refusal"
                refusals[reason, default: 0] += 1
                if contents() != before || copies() != copiesBefore { fail("a refusal of \(part) changed something") }
            }
        }
        guard !installed.isEmpty else { continue }

        // Sometimes the person edits a setting of their own while ours are there: a
        // plain new value, or, where the accented key is there, its value or the key
        // itself changed to the other spelling of the same letters.
        enum Edit { case plain, value, key }
        let editing = Int.random(in: 0..<3, using: &random) == 0
        var edit = Edit.plain
        if editing, let now = contents(), let parsed = try? OrderedJSON.parse(now), let pairs = parsed.objectPairs {
            edit = pairs.contains { exact($0.key, accentKey) } ? pick([.plain, .value, .key]) : .plain
            let edited: OrderedJSON = switch edit {
            case .plain: parsed.setting("model", to: .string("edited by hand"))
            case .value: .object(pairs.map { exact($0.key, accentKey) ? ($0.key, .string(accentValueOther)) : $0 })
            case .key: .object(pairs.map { exact($0.key, accentKey) ? (accentKeyOther, $0.value) : $0 })
            }
            try? Data((edited.rendered() + "\n").utf8).write(to: file)
        }
        for part in installed.shuffled(using: &random) {
            do {
                try ClaudeIntegration.apply(try ClaudeIntegration.uninstallPlan(part, home: home))
            } catch {
                fail("turning \(part) off was refused: \(error)")
            }
        }
        let found = ClaudeIntegration.installed(home: home)
        if found.any { fail("an entry of ours was left behind") }
        if editing {
            edits += 1
            let after = contents().flatMap { try? OrderedJSON.parse($0) }?.objectPairs ?? []
            func value(_ key: String) -> String? { after.last { exact($0.key, key) }?.value.stringValue }
            let kept = switch edit {
            case .plain: value("model").map { exact($0, "edited by hand") } ?? false
            case .value: value(accentKey).map { exact($0, accentValueOther) } ?? false
            case .key: value(accentKeyOther) != nil && value(accentKey) == nil
            }
            if edit == .value { valueFlips += 1 }
            if edit == .key { keyFlips += 1 }
            if !kept { fail("the person's own \(edit) edit was lost") }
        } else {
            roundTrips += 1
            if contents() != original { fail("on and off again did not give back the file byte for byte") }
            if !copies().isEmpty { fail("a copy was left behind after a clean round trip") }
        }
    }
    expect(roundTrips >= 100 && edits >= 20 && valueFlips >= 10 && keyFlips >= 10 && refusals["duplicateKey", default: 0] >= 10 && refusals["unexpectedShape", default: 0] >= 10,
           "The generated settings files cover clean round trips (\(roundTrips)), edits made meanwhile (\(edits), of which \(valueFlips) change a value's spelling and \(keyFlips) a key's) and refusals (\(refusals.sorted { $0.key < $1.key }))")
    expect(problems.isEmpty, "Every generated settings file goes through the installer as promised (\(problems.count) did not; first: \(problems.first ?? "none"))")
}
