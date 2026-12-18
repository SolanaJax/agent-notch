import Foundation
import AgentNotchCore

// The small Phase 4 extras: keeping the Mac awake, the outage marks and the quiet
// notice sound. All three are decisions in core; the app only acts on them.
@MainActor
func runExtrasChecks() {
    runKeepAwakeChecks()
    runOutageChecks()
    runSoundChecks()
}

@MainActor
private func runKeepAwakeChecks() {
    func session(_ id: String, _ state: SessionState, closed: Bool = false) -> AgentSession {
        var session = AgentSession(id: id, providerID: "claude", cwd: "/Users/test/work", lastActive: .now, state: state, model: nil, branch: nil, gauges: [], completionSignal: false)
        session.isClosed = closed
        return session
    }
    let working = session("claude:a", .working)
    let waiting = session("claude:b", .waiting)
    let idle = session("claude:c", .idle)
    let closedWorking = session("claude:d", .working, closed: true)

    expect(KeepAwake.wanted(enabled: true, sessions: [idle, working]), "Keeping awake is wanted while the setting is on and a session works")
    expect(!KeepAwake.wanted(enabled: false, sessions: [working]), "Keeping awake is never wanted with the setting off")
    expect(!KeepAwake.wanted(enabled: true, sessions: [waiting, idle]), "A session waiting on the person does not keep the Mac awake")
    expect(!KeepAwake.wanted(enabled: true, sessions: [closedWorking]), "A closed session does not keep the Mac awake")
    expect(!KeepAwake.wanted(enabled: true, sessions: []), "No sessions, no keeping awake")
}

@MainActor
private func runOutageChecks() {
    let folder = fixtures.appending(path: "status")
    func feed(_ id: String) -> ProviderStatus.Feed { ProviderStatus.feeds.first { $0.providerID == id }! }
    func parse(_ name: String, _ id: String) -> ProviderOutage?? {
        ProviderStatus.parse((try? Data(contentsOf: folder.appending(path: name))) ?? Data(), feed: feed(id))
    }

    expect(Set(ProviderStatus.feeds.map(\.providerID)) == ["claude", "codex"], "Only Claude and Codex have a status feed; Cursor has no stable one")
    expect(ProviderStatus.feeds.allSatisfy { $0.url.scheme == "https" && $0.url.query == nil }, "Status feeds are plain https addresses that carry nothing about the person")
    expect(ProviderStatus.interval == 600 && ProviderStatus.staleAfter > ProviderStatus.interval, "Status pages are asked every ten minutes and an answer outlives one failed request")

    let outage = parse("claude-outage.json", "claude")
    expect(outage??.component == "Claude Code" && outage??.level == .partial, "The worst watched Claude component is the one shown, by its short name")
    expect(outage??.text == "Claude Code partly down", "The mark reads as plain words")

    expect(parse("claude-unknown-status.json", "claude") == .some(nil), "An unknown status word and an unwatched component down are not an outage")
    expect(parse("codex-missing-component.json", "codex").map { $0?.text } == .some("Codex CLI down"), "A watched component missing from the page is skipped and the rest still count")
    expect(parse("not-json.json", "claude") == nil, "A page that is not JSON is unreadable, not fine")
    expect(parse("no-components.json", "claude") == nil, "A page with no components list is unreadable, not fine")

    let laterWorse = Data(#"{"components":[{"name":"Claude Code","status":"degraded_performance"},{"name":"Claude API (api.anthropic.com)","status":"major_outage"}]}"#.utf8)
    expect(ProviderStatus.parse(laterWorse, feed: feed("claude")).map { $0?.text } == .some("Claude API down"), "The worst component wins, whatever its place on the page")

    let levels = ["under_maintenance", "degraded_performance", "partial_outage", "major_outage", "full_outage", "operational"]
    let words = levels.map { status -> String? in
        let data = Data(#"{"components":[{"name":"Codex API","status":"\#(status)"}]}"#.utf8)
        return ProviderStatus.parse(data, feed: feed("codex"))??.level.words
    }
    expect(words == ["maintenance", "running slow", "partly down", "down", "down", nil], "Each status word maps to one plain level, and operational to none")
}

@MainActor
private func runSoundChecks() {
    expect(ApprovalGate.quietsSound(front: .window, windowKnown: true), "The session's own window in front quiets the notice sound")
    expect(!ApprovalGate.quietsSound(front: .application, windowKnown: true), "Another window of the same app in front still plays the sound")
    expect(ApprovalGate.quietsSound(front: .application, windowKnown: false), "With no known window, the session's app in front quiets the sound")
    expect(!ApprovalGate.quietsSound(front: .elsewhere, windowKnown: false) && !ApprovalGate.quietsSound(front: .elsewhere, windowKnown: true), "Anything else in front plays the sound")
}
