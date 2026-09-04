#if canImport(XCTest)
import XCTest
@testable import AgentNotchCore

/// A small XCTest mirror of the self-test for machines with Xcode. The complete
/// suite is `swift run agentnotch-selftest Tests/Fixtures`.
final class SessionParsersTests: XCTestCase {
    func testCodexUsesCurrentTokenUsageAndRateLimit() {
        let session = parseCodex("codex", now: date("2026-08-30T10:07:00Z"))
        XCTAssertEqual(session?.cwd, "/Users/test/work/acme")
        XCTAssertEqual(session?.state, .working)
        XCTAssertEqual(session?.branch, "main")
        XCTAssertEqual(session?.source, .editor)
        XCTAssertEqual(session?.gauges.first(where: { $0.id == "context" })?.percentage ?? 0, 23.22, accuracy: 0.02)
        XCTAssertEqual(session?.gauges.first(where: { $0.id == "quota" })?.percentage, 42)
    }

    func testClaudeContextUsesDocumentedFallbackWindow() throws {
        let session = parseClaude("claude", now: date("2026-08-30T10:02:00Z"))
        let context = try XCTUnwrap(session?.gauges.first)
        XCTAssertTrue(context.isEstimated)
        XCTAssertEqual(context.percentage, 17, accuracy: 0.001)
        XCTAssertEqual(session?.state, .idle)
    }

    func testMalformedAndSubagentLinesAreIgnored() {
        var folder = CodexTranscriptFolder()
        for line in ["not-json"] + fixture("codex", "codex-subagent") { folder.ingest(line: line) }
        XCTAssertNil(folder.finalize(sessionID: "hidden", now: .now))
    }

    func testTerminalSessionsAreKeptAndLabelled() {
        XCTAssertEqual(parseCodex("codex-cli")?.source, .terminal)
        XCTAssertEqual(parseClaude("claude-cli")?.source, .terminal)
    }

    func testClaudeToolUseRemainsWorking() {
        XCTAssertEqual(parseClaude("claude-tool-use", now: date("2026-08-30T10:02:00Z"))?.state, .working)
    }

    func testCodexCompletionIsExplicit() {
        let session = parseCodex("codex-complete", now: date("2026-08-30T10:05:00Z"))
        XCTAssertEqual(session?.state, .idle)
        XCTAssertEqual(session?.completionSignal, true)
    }

    func testFreshClaudeQuotaCachePrefersFiveHourAndRejectsStaleOrMalformedData() throws {
        let data = try Data(contentsOf: fixtureURL("claude", "claude-quota-fresh", extension: "json"))
        XCTAssertEqual(ClaudeQuotaCache.gauges(from: data, now: date("2026-08-30T10:00:00Z")).first?.percentage, 31)
        XCTAssertTrue(ClaudeQuotaCache.gauges(from: data, now: date("2026-08-30T12:00:01Z")).isEmpty)
        XCTAssertTrue(ClaudeQuotaCache.gauges(from: Data("bad".utf8)).isEmpty)
    }

    func testWindowTitleMatcher() {
        XCTAssertTrue(WindowMatching.matchesWindowTitle("acme — Visual Studio Code", cwd: "/Users/test/work/acme"))
        XCTAssertFalse(WindowMatching.matchesWindowTitle("different — Visual Studio Code", cwd: "/Users/test/work/acme"))
    }

    func testPartialSettingsDecodeWithDefaults() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"notch":{"placement":"right"}}"#.utf8))
        XCTAssertEqual(settings.notch.placement, .right)
        XCTAssertEqual(settings.notices.finishedSeconds, 7)
    }

    private func parseCodex(_ name: String, now: Date = .now) -> AgentSession? {
        var folder = CodexTranscriptFolder()
        for line in fixture("codex", name) { folder.ingest(line: line) }
        return folder.finalize(sessionID: name, now: now)
    }

    private func parseClaude(_ name: String, now: Date = .now) -> AgentSession? {
        var folder = ClaudeTranscriptFolder()
        for line in fixture("claude", name) { folder.ingest(line: line) }
        return folder.finalize(sessionID: name, now: now)
    }

    private func fixtureURL(_ provider: String, _ name: String, extension ext: String = "jsonl") -> URL {
        Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/\(provider)")!
    }

    private func fixture(_ provider: String, _ name: String) -> [String] {
        try! String(contentsOf: fixtureURL(provider, name), encoding: .utf8).components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    private func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string)!
    }
}
#endif
