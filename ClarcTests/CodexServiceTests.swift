import XCTest
import SwiftUI
import ClarcCore
@testable import Clarc

@MainActor
final class CodexServiceTests: XCTestCase {
    func testCLIUpdateUsesResolvedPathAndReadsInstalledVersion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("codex")
        let fixture = """
        #!/bin/sh
        case "$1" in
          --version) echo warning >&2; echo "codex-cli $(cat "$0.version")" ;;
          update) if [ -f "$0.fail" ]; then echo "update denied" >&2; exit 1; fi
                  echo "2.0" > "$0.version" ;;
          *) exit 2 ;;
        esac
        """
        try fixture.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try "1.0".write(to: binary.appendingPathExtension("version"), atomically: true, encoding: .utf8)
        let path = directory.path + ":/usr/bin:/bin"
        let service = CodexService()
        let before = try await service.installedVersion(path: path)
        XCTAssertEqual(before, "1.0")
        try await service.updateCLI(path: path)
        let after = try await service.installedVersion(path: path)
        XCTAssertEqual(after, "2.0")
        try Data().write(to: binary.appendingPathExtension("fail"))
        do {
            try await service.updateCLI(path: path)
            XCTFail("Expected update failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, "update denied")
        }
    }

    func testThreadResumeApprovalAndTranscript() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("codex")
        // Fail the turn if a reconnect drops the thread, sandbox, image or approval response.
        let fixture = #"""
        #!/bin/sh
        set -eu
        read -r init
        echo '{"id":1,"result":{}}'
        read -r initialized
        read -r thread
        for required in thread/resume workspace-write on-request saved-thread gpt-test; do
            case "$thread" in *"$required"*) ;; *) exit 2 ;; esac
        done
        echo '{"id":2,"result":{"thread":{"id":"saved-thread"},"model":"gpt-test"}}'
        read -r turn
        for required in turn/start localImage fixture.png '"effort":"ultra"' '"serviceTierForTurn":"priority"'; do
            case "$turn" in *"$required"*) ;; *) exit 3 ;; esac
        done
        echo '{"id":3,"result":{}}'
        echo '{"method":"turn/started","params":{"turn":{"id":"turn-1"}}}'
        read -r steer
        for required in turn/steer '"threadId":"saved-thread"' '"expectedTurnId":"turn-1"' follow-up localImage steer.png; do
            case "$steer" in *"$required"*) ;; *) exit 5 ;; esac
        done
        echo '{"id":4,"result":{"turnId":"turn-1"}}'
        echo '{"id":70,"method":"item/fileChange/requestApproval","params":{"itemId":"file"}}'
        read -r reply
        case "$reply" in *decline*) ;; *) exit 4 ;; esac
        echo '{"method":"item/agentMessage/delta","params":{"itemId":"browser","delta":"::brow"}}'
        echo '{"method":"item/agentMessage/delta","params":{"itemId":"browser","delta":"ser-complete{title=\u0022Checked toolbar\u0022}"}}'
        echo '{"method":"item/completed","params":{"item":{"type":"agentMessage","id":"browser","text":"::browser-complete{title=\u0022Checked toolbar\u0022}"}}}'
        echo '{"method":"item/agentMessage/delta","params":{"itemId":"text","delta":"hello"}}'
        echo '{"method":"item/completed","params":{"item":{"type":"agentMessage","id":"text","text":"hello"}}}'
        echo '{"method":"item/completed","params":{"item":{"type":"agentMessage","id":"answer","text":"final"}}}'
        echo '{"method":"item/completed","params":{"item":{"type":"agentMessage","id":"answer","text":"final"}}}'
        echo '{"method":"item/completed","params":{"item":{"id":"js","type":"mcpToolCall","tool":"js","server":"cua_repl","arguments":{"title":"Read toolbar"},"status":"completed","result":{"content":[{"text":"toolbar result"}]}}}}'
        echo '{"method":"item/completed","params":{"item":{"id":"failed","type":"mcpToolCall","tool":"js","status":"failed","error":{"message":"fixture failure"}}}}'
        echo '{"method":"turn/completed","params":{"turn":{"status":"completed"}}}'
        """#
        try fixture.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let service = CodexService()
        let id = UUID()
        var approvals: [String] = []
        var tools: [ToolCall] = []
        let stream = service.send(id: id, path: directory.path, cwd: directory.path, session: "saved-thread",
                                  model: "codex:gpt-test", effort: "ultra", serviceTier: "priority", mode: .acceptEdits,
                                  prompt: "fixture", images: ["/tmp/fixture.png"]) { method, _, reply in
            approvals.append(method)
            reply(["decision": "decline"])
        }
        var textItems: [String] = []
        var turnID: String?
        var succeeded = false
        for await event in stream {
            switch event {
            case .codexText(let delta, let id, false): textItems.append(id + "=" + delta)
            case .codexTool(let tool): tools.append(tool)
            case .codexTurn(let activeTurn):
                turnID = activeTurn
                try await service.steer(id: id, prompt: "follow-up", images: ["/tmp/steer.png"], temporaryFiles: [])
            case .result(let result): succeeded = !result.isError
            default: break
            }
        }
        XCTAssertTrue(succeeded, service.takeError(id) ?? "Missing result")
        XCTAssertEqual(textItems, ["text=hello", "answer=final"])
        XCTAssertEqual(tools.map(\.isError), [false, true])
        XCTAssertEqual(tools.first?.input["arguments"]?["title"]?.stringValue, "Read toolbar")
        XCTAssertNil(tools.first?.input["result"])
        XCTAssertTrue(tools.first?.result?.contains("toolbar result") == true)
        XCTAssertEqual(turnID, "turn-1")
        XCTAssertEqual(approvals, ["item/fileChange/requestApproval"])
    }

    func testImmediateResendWaitsForInterruptedWriterToExit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("codex")
        let fixture = #"""
        #!/bin/sh
        set -eu
        cd "$(dirname "$0")"
        read -r init
        echo '{"id":1,"result":{}}'
        read -r initialized
        read -r thread
        if ! mkdir writer; then
            echo '{"id":2,"error":{"message":"already has an active writer"}}'
            exit
        fi
        # Simulate a writer with a userspace shutdown step after turn/completed.
        # Record premature termination separately from contention on the next resume.
        trap 'touch terminated-before-release; exit 1' TERM
        echo '{"id":2,"result":{"thread":{"id":"saved-thread"}}}'
        read -r turn
        echo '{"id":3,"result":{}}'
        echo '{"method":"turn/started","params":{"turn":{"id":"turn-1"}}}'
        if [ ! -f interrupted ]; then
            read -r interrupt
            case "$interrupt" in *turn/interrupt*) touch interrupted ;; *) exit 2 ;; esac
            echo '{"method":"turn/completed","params":{"turn":{"status":"interrupted"}}}'
        else
            echo '{"method":"turn/completed","params":{"turn":{"status":"completed"}}}'
        fi
        # The server accepts more input until Clarc closes stdin. Exit only
        # after the durable writer has been released.
        if read -r extra; then exit 3; fi
        sleep 0.05
        rmdir writer
        """#
        try fixture.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let service = CodexService()
        func send(_ id: UUID) -> AsyncStream<StreamEvent> {
            service.send(id: id, path: directory.path + ":/usr/bin:/bin", cwd: directory.path,
                         session: "saved-thread", model: CodexService.defaultModel, effort: nil,
                         mode: .default, prompt: "fixture", images: []) { _, _, _ in }
        }
        let first = UUID()
        for await event in send(first) {
            if case .codexTurn = event {
                service.cancel(first)
                let second = UUID()
                var completed = false
                for await next in send(second) {
                    if case .result(let result) = next { completed = !result.isError }
                }
                // The second result is also delivered before its server exits.
                // Keep the fixture directory alive until both writers have cleaned up.
                let lock = directory.appendingPathComponent("writer").path
                let deadline = ContinuousClock.now + .seconds(2)
                while completed, FileManager.default.fileExists(atPath: lock), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: lock))
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("terminated-before-release").path))
                XCTAssertTrue(completed, service.takeError(second) ?? "Missing resumed result")
                return
            }
        }
        XCTFail("First turn did not start")
    }

    func testUnresponsiveWriterExitsAfterShutdownDeadline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("codex")
        let fixture = #"""
        #!/usr/bin/python3
        import pathlib, signal, sys, time
        directory = pathlib.Path(__file__).parent
        signal.signal(signal.SIGTERM, lambda *_: (directory / "term").touch())
        sys.stdin.readline()
        print('{"id":1,"result":{}}', flush=True)
        sys.stdin.read()
        (directory / "eof").touch()
        time.sleep(15)
        (directory / "natural-exit").touch()
        """#
        try fixture.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let connection = try CodexConnection(path: directory.path)
        try await connection.initialize()
        connection.close(afterCompletedTurn: true)
        await connection.termination.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("eof").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("term").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("natural-exit").path))
    }

    func testCodexControlsUseProviderSettingsAndCatalog() {
        let app = AppState()
        let defaults = UserDefaults.standard
        let savedClaude = defaults.object(forKey: "selectedPermissionMode")
        let savedCodex = defaults.object(forKey: "codexPermissionMode")
        defer {
            defaults.set(savedClaude, forKey: "selectedPermissionMode")
            defaults.set(savedCodex, forKey: "codexPermissionMode")
        }
        app.permissionMode = .bypassPermissions
        app.codexPermissionMode = .acceptEdits
        XCTAssertEqual(app.defaultPermissionMode(for: "opus"), .bypassPermissions)
        XCTAssertEqual(app.defaultPermissionMode(for: CodexService.defaultModel), .acceptEdits)
        XCTAssertEqual(CodexService.policy(for: .default).sandbox, "read-only")
        XCTAssertEqual(CodexService.policy(for: .default).approval, "on-request")
        XCTAssertEqual(CodexService.policy(for: .auto).reviewer, "auto_review")
        XCTAssertEqual(CodexService.policy(for: .acceptEdits).reviewer, "user")
        XCTAssertFalse(app.availableModels.contains(CodexService.defaultModel))
        app.codexInstalled = true
        app.codexCatalog = [.init(id: "fixture", efforts: ["high"], isDefault: true)]
        XCTAssertTrue(app.availableModels.contains("codex:fixture"))
        XCTAssertEqual(app.efforts(for: CodexService.defaultModel), ["high"])
        XCTAssertTrue(app.efforts(for: "codex:missing").isEmpty)
    }

    func testCodexSpeedSelectionFollowsModelAndSlashCommand() async {
        let app = AppState()
        let window = WindowState()
        let fixture = "clarc-test-" + UUID().uuidString
        let model = "codex:" + fixture
        let tier = CodexService.ServiceTier(id: "priority", name: "Fast", description: "")
        app.codexCatalog = [.init(id: fixture, efforts: ["high"], isDefault: true, serviceTiers: [tier])]
        window.sessionModel = model
        defer { app.setSpeed(nil, for: model) }

        await app.sendSlashCommand("/fast on", in: window)
        XCTAssertEqual(app.speed(for: CodexService.defaultModel), "priority")
        XCTAssertNil(app.speed(for: "codex:other"))
        XCTAssertNil(app.speed(for: "opus"))
        await app.sendSlashCommand("/fast off", in: window)
        XCTAssertEqual(app.speed(for: model), "default")
        await app.sendSlashCommand("/fast auto", in: window)
        XCTAssertNil(app.speed(for: model))
    }

    func testLiveCodexInterruptDuringTextAndImmediatelyResume() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CLARC_LIVE_INTERRUPT"] == "1")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = Project(name: "Live Codex interrupt", path: directory.path)
        defer { UserDefaults.standard.removeObject(forKey: "projectModel-" + project.id.uuidString) }
        let app = AppState()
        let window = WindowState()
        window.selectedProject = project
        app.setSessionModel(CodexService.defaultModel, in: window)
        let token = "QA-" + UUID().uuidString.prefix(8)
        window.inputText = "Remember the reference code " + token + ". Without tools, write 80 numbered lines of distinct nature descriptions. Start directly with line 1."
        await app.send(in: window)
        let deadline = ContinuousClock.now + .seconds(90)
        while app.isStreaming(in: window), ContinuousClock.now < deadline,
              !app.messages(in: window).contains(where: { $0.role == .assistant && !$0.content.isEmpty && $0.isStreaming }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let partial = app.messages(in: window).last { $0.role == .assistant && !$0.content.isEmpty && $0.isStreaming }
        guard app.isStreaming(in: window), let partial else {
            await app.cancelStreaming(in: window)
            return XCTFail("No in-flight answer text observed before the stop")
        }
        let id = try XCTUnwrap(window.currentSessionId)
        let stop = ContinuousClock.now
        await app.cancelStreaming(in: window)
        window.inputText = "Without tools, reply with only the reference code I gave in my previous message."
        let resend = ContinuousClock.now
        await app.send(in: window)
        let task = try XCTUnwrap(app.sessionStates[id]?.streamTask)
        await task.value
        XCTAssertEqual(window.currentSessionId, id)
        let reply = try XCTUnwrap(app.messages(in: window).last)
        XCTAssertFalse(reply.isError, reply.content)
        XCTAssertEqual(reply.content.trimmingCharacters(in: .whitespacesAndNewlines), token)
        let native = try await app.codex.call(path: app.claude.resolvedShellPath(), method: "thread/read",
                                              params: ["threadId": id, "includeTurns": true])
        let thread = try XCTUnwrap(native["thread"] as? [String: Any])
        XCTAssertEqual(thread["id"] as? String, id)
        let turns = try XCTUnwrap(thread["turns"] as? [[String: Any]])
        let statuses = turns.compactMap { $0["status"] as? String }
        XCTAssertEqual(statuses, ["interrupted", "completed"])
        print("Live interrupt check: partial=\(partial.content.count) chars; stop-to-resend=\(stop.duration(to: resend)); native=\(statuses); response=\(reply.content)")
    }

    /// Opt-in because this calls both signed-in providers and consumes account usage.
    func testLiveCodexClaudeCodexInOneConversation() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CLARC_LIVE_ROUND_TRIP"] == "1")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = Project(name: "Clarc live round trip", path: directory.path)
        defer { UserDefaults.standard.removeObject(forKey: "projectModel-" + project.id.uuidString) }
        let app = AppState()
        let window = WindowState()
        window.selectedProject = project
        func turn(_ model: String, _ prompt: String) async throws -> String {
            let before = window.currentSessionId
            app.setSessionModel(model, in: window)
            XCTAssertEqual(window.currentSessionId, before)
            window.inputText = prompt
            await app.send(in: window)
            let session = try XCTUnwrap(window.currentSessionId)
            let task = try XCTUnwrap(app.sessionStates[session]?.streamTask)
            await task.value
            if let before { XCTAssertEqual(window.currentSessionId, before) }
            let last = try XCTUnwrap(app.messages(in: window).last)
            return try XCTUnwrap(last.role == .assistant && !last.isError ? last.content.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
                                 "Provider failed: " + last.content)
        }

        let token = "QA-" + UUID().uuidString.prefix(8)
        let first = try await turn(CodexService.defaultModel, "Without using tools, reply only with " + token)
        XCTAssertEqual(first, token)
        let sessionID = try XCTUnwrap(window.currentSessionId)
        let second = try await turn("haiku", "Without tools, append -RED to the previous assistant's exact answer. Reply only with the result.")
        XCTAssertEqual(second, token + "-RED")
        let third = try await turn(CodexService.defaultModel, "Without tools, append -BLUE to the previous assistant's exact answer. Reply only with the result.")
        XCTAssertEqual(third, token + "-RED-BLUE")
        await app.loadSessionHistory(in: window)
        XCTAssertEqual(app.allSessionSummaries.map(\.id), [sessionID])
        let saved = try XCTUnwrap(app.persistence.loadLegacySessionSync(projectId: project.id, sessionId: sessionID))
        XCTAssertEqual(saved.messages.filter { $0.role == .user }.count, 3)
        let replies = saved.messages.filter { $0.role == .assistant && !$0.content.isEmpty }
        XCTAssertEqual(replies.map(\.content), [first, second, third])
        XCTAssertEqual(replies.compactMap(\.responseProvider), [.openAI, .claude, .openAI])
        XCTAssertEqual(saved.messages.compactMap(\.providerTurn).last?.session, sessionID)
    }

    func testHistoryMarksFollowCompletedProvidersAcrossHistoryFormats() throws {
        let conversation = UUID().uuidString
        let project = UUID()
        var first = ChatMessage(role: .assistant, content: "First reply")
        first.responseProvider = .openAI
        var request = ChatMessage(role: .user, content: "Review")
        request.providerTurn = ProviderTurn(conversation: conversation, provider: .claude, session: nil)
        var failed = ChatMessage(role: .assistant, content: "Login expired", isError: true)
        failed.responseProvider = .claude
        func session(_ messages: [ChatMessage]) -> ChatSession {
            ChatSession(id: conversation, projectId: project, messages: messages, model: "haiku", origin: .mixed)
        }
        XCTAssertEqual(session([first, request, failed]).summary.displayedProviders, [.openAI])
        var answer = ChatMessage(role: .assistant, content: "Reviewed")
        answer.responseProvider = .claude
        request.providerTurn?.through = answer.id
        let data = try JSONEncoder().encode(session([first, request, answer]))
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(ChatSession.Summary.self, from: data).displayedProviders, [.claude, .openAI])
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "historyProviders")
        XCTAssertEqual(try decoder.decode(ChatSession.Summary.self, from: JSONSerialization.data(withJSONObject: legacy)).displayedProviders,
                       [.claude, .openAI])
    }

    func testHistoryMarksFitBothSidebarAppearances() throws {
        for scheme in [ColorScheme.light, .dark] {
            let preview = HStack(spacing: 8) {
                HistoryProviderMarks(providers: [.claude], size: 12)
                HistoryProviderMarks(providers: [.openAI], size: 12)
                HistoryProviderMarks(providers: [.claude, .openAI], size: 12)
            }
            .padding(6)
            .background(scheme == .dark ? Color.black : Color.white)
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: preview)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.nsImage)
            XCTAssertEqual(image.size.height, 24, accuracy: 1)
            XCTAssertLessThan(image.size.width, 76)
            let attachment = XCTAttachment(image: image)
            attachment.name = scheme == .dark ? "History marks dark" : "History marks light"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testMixedConversationAcrossProvidersAndReopen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = Project(name: "Mixed round trip fixture", path: dir.path)
        defer { UserDefaults.standard.removeObject(forKey: "projectModel-" + project.id.uuidString) }
        // Both processes return native IDs different from Clarc's conversation ID.
        let claudeFixture = #"""
        #!/bin/sh
        set -eu
        case "$*" in *--session-id*|*"--resume native-claude"*) ;; *) exit 1 ;; esac
        read -r line
        touch native-claude.jsonl
        case "$line" in
          *restore-missing-session*)
            case "$*" in *--session-id*) ;; *) exit 1 ;; esac
            case "$line" in *"reference code is fixture"*fixture-RED-BLUE-END*) ;; *) exit 1 ;; esac
            answer="restored" ;;
          *-RED-BLUE*)
            case "$*" in *"--resume native-claude"*) ;; *) exit 1 ;; esac
            case "$line" in *"reference code is fixture"*) exit 1 ;; esac
            answer="fixture-RED-BLUE-END" ;;
          *"reference code is fixture"*) answer="fixture-RED" ;;
          *) exit 1 ;;
        esac
        echo '{"type":"system","subtype":"init","session_id":"native-claude"}'
        echo "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"$answer\"}]}}"
        echo '{"type":"result","session_id":"native-claude","is_error":false}'
        """#
        let codexFixture = #"""
        #!/bin/sh
        set -eu
        read -r init
        echo '{"id":1,"result":{}}'
        read -r initialized
        read -r thread
        case "$thread" in *thread/resume*) ;; *) exit 1 ;; esac
        echo '{"id":2,"result":{"thread":{"id":"native-codex"}}}'
        read -r turn
        case "$turn" in *"reference code is fixture"*) exit 1 ;; *fixture-RED*) ;; *) exit 1 ;; esac
        echo '{"id":3,"result":{}}'
        echo '{"method":"item/completed","params":{"item":{"type":"agentMessage","id":"answer","text":"fixture-RED-BLUE"}}}'
        echo '{"method":"turn/completed","params":{"turn":{"status":"completed"}}}'
        """#
        for (name, script) in [("claude", claudeFixture), ("codex", codexFixture)] {
            let executable = dir.appendingPathComponent(name)
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        let app = AppState(cliDirectory: dir, claudeProjectDirectory: dir)
        let window = WindowState()
        window.selectedProject = project
        let nonce = "fixture"
        let seed = ChatSession(id: UUID().uuidString, projectId: project.id, title: "Round trip fixture",
                               messages: [.init(role: .user, content: "Our reference code is " + nonce),
                                          .init(role: .assistant, content: "Understood.")], model: "codex:default", origin: .codex)
        try await app.persistence.saveSession(seed)
        defer { try? FileManager.default.removeItem(at: app.persistence.legacySessionURL(projectId: project.id, sessionId: seed.id)) }
        func open(_ app: AppState, _ window: WindowState) async throws {
            window.selectedProject = project
            app.codexCatalog = [.init(id: "fixture", efforts: [], isDefault: true, serviceTiers: [])]
            await app.loadSessionHistory(in: window)
            let summary = try XCTUnwrap(app.allSessionSummaries.first { $0.id == seed.id })
            await app.resumeSession(summary.makeSession(), in: window)
        }
        func turn(_ app: AppState, _ window: WindowState, _ model: String, _ prompt: String, _ expected: String) async throws {
            app.setSessionModel(model, in: window)
            window.inputText = prompt
            await app.send(in: window)
            let task = try XCTUnwrap(app.sessionStates[seed.id]?.streamTask)
            await task.value
            XCTAssertEqual(window.currentSessionId, seed.id)
            let answer = try XCTUnwrap(app.messages(in: window).last)
            XCTAssertFalse(answer.isError, answer.content)
            XCTAssertEqual(answer.content.trimmingCharacters(in: .whitespacesAndNewlines), expected)
            XCTAssertEqual(app.allSessionSummaries.map(\.id), [seed.id])
        }
        try await open(app, window)
        try await turn(app, window, "haiku", "Without tools, reply only with the reference code followed by -RED.", nonce + "-RED")
        let reopened = AppState(cliDirectory: dir, claudeProjectDirectory: dir)
        let secondWindow = WindowState()
        try await open(reopened, secondWindow)
        try await turn(reopened, secondWindow, CodexService.defaultModel, "Without tools, repeat the previous assistant's exact answer with -BLUE appended. Output only that string.", nonce + "-RED-BLUE")
        try await turn(reopened, secondWindow, "haiku", "Without tools, repeat the previous assistant's exact answer with -END appended. Output only that string.", nonce + "-RED-BLUE-END")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("native-claude.jsonl"))
        try await turn(reopened, secondWindow, "haiku", "restore-missing-session", "restored")
        let saved = try XCTUnwrap(app.persistence.loadLegacySessionSync(projectId: project.id, sessionId: seed.id))
        XCTAssertEqual(saved.origin, .mixed)
        XCTAssertEqual(saved.messages.filter { $0.role == .assistant }.compactMap(\.responseProvider),
                       [.openAI, .claude, .openAI, .claude, .claude])
        XCTAssertEqual(saved.messages.filter { $0.role == .user }.count, 5)
    }

    func testReopenRecoversConfirmedClaudeTurnWithoutDispatch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(cliDirectory: dir, claudeProjectDirectory: dir)
        let project = Project(name: "Recovery", path: dir.path)
        let window = WindowState()
        window.selectedProject = project
        let id = UUID().uuidString
        let native = UUID().uuidString
        var request = ChatMessage(role: .user, content: "Perform fixture action")
        request.providerTurn = ProviderTurn(conversation: id, provider: .claude, session: native)
        let seed = ChatSession(id: id, projectId: project.id, messages: [request], model: "haiku", origin: .mixed)
        try await app.persistence.saveSession(seed)
        let file = app.persistence.legacySessionURL(projectId: project.id, sessionId: id)
        defer { try? FileManager.default.removeItem(at: file) }
        let marker = "[Clarc turn " + request.id.uuidString + "]\n"
        let userRow: [String: Any] = ["sessionId": native, "type": "user", "message": ["content": marker + request.content]]
        let resultRow: [String: Any] = ["sessionId": native, "type": "assistant", "message": [
            "stop_reason": "end_turn", "content": [["type": "text", "text": "action completed once"]]]]
        let nativeFile = dir.appendingPathComponent(native + ".jsonl")
        let rows = try [userRow, resultRow].map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try rows.joined(separator: "\n").write(to: nativeFile, atomically: true, encoding: .utf8)
        await app.loadSessionHistory(in: window)
        XCTAssertEqual(app.allSessionSummaries.map(\.id), [id])
        await app.resumeSession(seed, in: window)
        for _ in 0..<100 {
            if app.persistence.loadLegacySessionSync(projectId: project.id, sessionId: id)?.messages.count == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let saved = try XCTUnwrap(app.persistence.loadLegacySessionSync(projectId: project.id, sessionId: id))
        XCTAssertEqual(saved.messages.map(\.content), [request.content, "action completed once"])
        XCTAssertEqual(saved.messages.first?.providerTurn?.through, saved.messages.last?.id)
        let other = await app.claude.completedReply(sessionID: native, cwd: dir.path, marker: "other request")
        XCTAssertNil(other)
        try rows[0].write(to: nativeFile, atomically: true, encoding: .utf8)
        let incomplete = await app.claude.completedReply(sessionID: native, cwd: dir.path, marker: marker)
        XCTAssertNil(incomplete)
        XCTAssertTrue(AppState.mixedPrompt(history: [request], request: "Check status").contains("Do not repeat"))
    }

    func testMissingCodexThreadRestoresContextBeforeOnlyDispatch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = #"""
        #!/bin/sh
        set -eu
        read -r init
        echo '{"id":1,"result":{}}'
        read -r initialized
        read -r resume
        case "$resume" in *thread/resume*) ;; *) exit 2 ;; esac
        echo '{"id":2,"error":{"code":-32600,"message":"no rollout found for missing thread"}}'
        read -r start
        case "$start" in *thread/start*) ;; *) exit 3 ;; esac
        echo '{"id":3,"result":{"thread":{"id":"recovered"}}}'
        read -r turn
        case "$turn" in *restored-context*) ;; *) exit 4 ;; esac
        echo '{"id":4,"result":{}}'
        echo '{"method":"turn/completed","params":{"turn":{"status":"completed"}}}'
        """#
        let executable = dir.appendingPathComponent("codex")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let service = CodexService()
        var checkpoints: [String] = []
        var success = false
        let stream = service.send(id: UUID(), path: dir.path, cwd: dir.path, session: "missing", model: "codex:default",
                                  effort: nil, mode: .default, prompt: "delta", images: [],
                                  missingThreadPrompt: { "restored-context" },
                                  beforeTurn: { checkpoints.append($0) }) { _, _, _ in }
        for await event in stream {
            if case .result(let result) = event { success = !result.isError }
        }
        XCTAssertTrue(success)
        XCTAssertEqual(checkpoints, ["recovered"])
        XCTAssertFalse(CodexService.missingThread("connection interrupted"))
    }

    func testKilledProviderDoesNotRepeatItsActionWhenChatReopens() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Record a side effect and the provider's final reply, then die before
        // Clarc receives a result event. A second dispatch would append another line.
        let script = #"""
        #!/usr/bin/python3
        import json, os, signal, sys
        if "--session-id" not in sys.argv:
            sys.exit(1)
        sid = sys.argv[sys.argv.index("--session-id") + 1]
        request = json.loads(sys.stdin.readline())["message"]["content"][0]["text"]
        with open("action-count", "a") as f:
            f.write("executed\n")
        with open(sid + ".jsonl", "w") as f:
            for role, content in [("user", request), ("assistant", [{"type":"text","text":"done once"}])]:
                f.write(json.dumps({"type":role,"sessionId":sid,"message":{
                    "role":role,"content":content,"stop_reason":"end_turn" if role == "assistant" else None}}) + "\n")
        os.kill(os.getpid(), signal.SIGKILL)
        """#
        let binary = dir.appendingPathComponent("claude")
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let app = AppState(cliDirectory: dir, claudeProjectDirectory: dir)
        let project = Project(name: "Killed provider", path: dir.path)
        let window = WindowState()
        window.selectedProject = project
        let seed = ChatSession(id: UUID().uuidString, projectId: project.id,
                               messages: [.init(role: .user, content: "first"), .init(role: .assistant, content: "ok")],
                               model: "haiku", origin: .mixed)
        try await app.persistence.saveSession(seed)
        defer { try? FileManager.default.removeItem(at: app.persistence.legacySessionURL(projectId: project.id, sessionId: seed.id)) }
        await app.loadSessionHistory(in: window)
        await app.resumeSession(seed, in: window)
        window.inputText = "Perform the fixture action"
        await app.send(in: window)
        let task = try XCTUnwrap(app.sessionStates[seed.id]?.streamTask)
        await task.value

        let reopened = AppState(cliDirectory: dir, claudeProjectDirectory: dir)
        let next = WindowState()
        next.selectedProject = project
        await reopened.loadSessionHistory(in: next)
        let summary = try XCTUnwrap(reopened.allSessionSummaries.first { $0.id == seed.id })
        await reopened.resumeSession(summary.makeSession(), in: next)
        for _ in 0..<150 {
            if reopened.messages(in: next).last?.content == "done once" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(reopened.messages(in: next).filter { $0.content == "done once" }.count, 1)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("action-count"), encoding: .utf8), "executed\n")
        XCTAssertEqual(reopened.allSessionSummaries.map(\.id), [seed.id])
    }

    func testProviderSwitchKeepsOriginalSessionAndDraft() {
        let app = AppState()
        let window = WindowState()
        let project = Project(name: "Fixture", path: "/tmp")
        defer { UserDefaults.standard.removeObject(forKey: "projectModel-" + project.id.uuidString) }
        let session = ChatSession(id: "original", projectId: project.id, model: "opus")
        app.allSessionSummaries = [session.summary]
        window.selectedProject = project
        window.currentSessionId = session.id
        window.inputText = "unsent"
        app.setSessionModel("codex:gpt-test", in: window)
        XCTAssertEqual(window.currentSessionId, session.id)
        XCTAssertEqual(window.sessionModel, "codex:gpt-test")
        XCTAssertEqual(window.inputText, "unsent")
        XCTAssertEqual(app.allSessionSummaries.first?.origin, .cliBacked)
        app.setSessionModel("opus", in: window)
        XCTAssertEqual(window.currentSessionId, session.id)
        XCTAssertEqual(window.inputText, "unsent")
    }
}

final class ClarcLinkTests: XCTestCase {
    func testMarkdownPreviewDestinations() throws {
        let cases = [
            ("/var/folders/tmp/dark.png", "file:///var/folders/tmp/dark.png"),
            ("/tmp/light%20mode.png", "file:///tmp/light%20mode.png"),
            ("file:///tmp/light.png", "file:///tmp/light.png"),
            ("example.com/image.png", "https://example.com/image.png"),
            ("//example.com/image.png", "https://example.com/image.png"),
            ("https://example.com/image.png", "https://example.com/image.png"),
        ]
        for (source, expected) in cases {
            let markdown = try AttributedString(markdown: "[Preview](\(source))")
            let url = try XCTUnwrap(markdown.runs.first?.link)
            XCTAssertEqual(ClarcLink.destination(for: url)?.absoluteString, expected, source)
        }
    }
}
