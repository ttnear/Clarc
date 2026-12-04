import Testing
import Foundation
@testable import ClarcCore

// Mapping the same jsonl lines twice must yield identical ChatMessages —
// otherwise reloadCommittedFromDisk replaces the whole committed list on every
// reload (IDs differ → Equatable mismatch), forcing SwiftUI to rebuild every row
// and visibly flicker the chat. Message identity must derive from the CLI line's
// stable `uuid`, not a fresh random UUID per parse.

@Suite("CLILineToBlocksMapper deterministic identity")
struct CLILineToBlocksMapperTests {

    @Test func fullSessionReadsUnicodeAndTitleBeforePartialTrailingLine() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID().uuidString
        let transcript = [
            #"{"type":"user","message":{"content":"안녕 🌤️"}}"#,
            #"{"type":"ai-title","aiTitle":"기록"}"#,
            #"{"type":"assistant""#
        ].joined(separator: "\r\n")
        try Data(transcript.utf8).write(to: directory.appendingPathComponent(id + ".jsonl"))
        let store = CLISessionStore(metaStore: SessionMetaStore(), projectDirectory: directory)
        let session = await store.loadFullSession(sid: id, cwd: directory.path, projectId: UUID())
        #expect(session?.title == "기록")
        #expect(session?.messages.map(\.content) == ["안녕 🌤️"])
    }

    @Test func summaryKeepsLatestTitleWithinPrefixAndReadsTimestampFromTail() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var lines = [
            #"{"type":"user","timestamp":"2026-06-02T10:00:00Z","message":{"content":"첫 질문"}}"#,
            #"{"type":"ai-title","aiTitle":"First title"}"#
        ]
        lines += Array(repeating: "{}", count: 397)
        lines.append(#"{"type":"ai-title","aiTitle":"마지막 제목"}"#)
        lines.append(#"{"type":"ai-title","aiTitle":"Outside the prefix","timestamp":"2026-06-03T11:00:00Z"}"#)
        try Data(lines.joined(separator: "\r\n").utf8).write(to: directory.appendingPathComponent("session.jsonl"))
        let store = CLISessionStore(metaStore: SessionMetaStore(), projectDirectory: directory)
        let summaries = await store.loadSummaries(cwd: directory.path, projectId: UUID(), metaCache: [:])
        let summary = try #require(summaries.first)
        #expect(summary.title == "마지막 제목")
        #expect(summary.createdAt == ISO8601DateFormatter().date(from: "2026-06-02T10:00:00Z"))
        #expect(summary.updatedAt == ISO8601DateFormatter().date(from: "2026-06-03T11:00:00Z"))
    }

    private func decodeLines(_ json: String) throws -> [CLISessionLine] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try json.split(separator: "\n").map {
            try decoder.decode(CLISessionLine.self, from: Data($0.utf8))
        }
    }

    private let sample = """
    {"type":"user","uuid":"11111111-1111-1111-1111-111111111111","timestamp":"2026-06-02T10:00:00Z","message":{"role":"user","content":"hello"}}
    {"type":"assistant","uuid":"22222222-2222-2222-2222-222222222222","timestamp":"2026-06-02T10:00:01Z","message":{"role":"assistant","content":[{"type":"text","text":"hi there"}]}}
    """

    @Test("Re-mapping identical lines produces identical messages (IDs stable)")
    func stableAcrossReparse() throws {
        let lines = try decodeLines(sample)
        let first = CLILineToBlocksMapper.map(lines: lines)
        let second = CLILineToBlocksMapper.map(lines: lines)
        #expect(first == second)
    }

    @Test("Message and text-block IDs derive from the CLI line uuid")
    func idsDeriveFromLineUuid() throws {
        let lines = try decodeLines(sample)
        let messages = CLILineToBlocksMapper.map(lines: lines)
        #expect(messages.count == 2)
        // Stable across reparse means non-empty, deterministic block IDs too.
        let blockIDs = messages.flatMap { $0.blocks.map(\.id) }
        let remapped = CLILineToBlocksMapper.map(lines: lines).flatMap { $0.blocks.map(\.id) }
        #expect(blockIDs == remapped)
    }

    @Test("Thinking blocks get deterministic ids across reparse")
    func thinkingBlocksDeterministic() throws {
        let json = """
        {"type":"assistant","uuid":"33333333-3333-3333-3333-333333333333","timestamp":"2026-06-02T10:00:00Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"answer"}]}}
        """
        let lines = try decodeLines(json)
        let first = CLILineToBlocksMapper.map(lines: lines)
        let second = CLILineToBlocksMapper.map(lines: lines)
        #expect(first == second)
        #expect(first.first?.blocks.contains(where: \.isThinking) == true)
    }
}

@Test func liveAndReloadedToolResultsKeepSeparateFailures() throws {
    let event = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"read","content":"ok"},{"type":"tool_result","tool_use_id":"bash","is_error":true,"content":[{"type":"text","text":"first"},{"type":"text","text":"second"}]}]}}"#
    let decoder = JSONDecoder()
    let data = Data(event.utf8)
    guard case .user(let user) = try decoder.decode(StreamEvent.self, from: data) else {
        Issue.record("Missing user event")
        return
    }
    #expect(user.toolResults.map(\.toolUseId) == ["read", "bash"])
    #expect(user.toolResults.map(\.content) == ["ok", "first\nsecond"])
    #expect(user.toolResults.map(\.isError) == [false, true])
    let assistant = #"{"type":"assistant","message":{"content":[{"type":"text","text":"  "},{"type":"tool_use","id":"read","name":"Read","input":{}},{"type":"tool_use","id":"bash","name":"Bash","input":{}}]}}"#
    let messages = CLILineToBlocksMapper.map(lines: try [Data(assistant.utf8), data].map {
        try decoder.decode(CLISessionLine.self, from: $0)
    })
    #expect(messages.count == 1)
    #expect(messages.first?.blocks.count == 2)
    #expect(messages.first?.blocks.last?.toolCall?.isError == true)
}
