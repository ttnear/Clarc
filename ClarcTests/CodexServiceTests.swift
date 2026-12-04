import XCTest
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
        for required in turn/start localImage fixture.png high; do
            case "$turn" in *"$required"*) ;; *) exit 3 ;; esac
        done
        echo '{"id":3,"result":{}}'
        echo '{"method":"turn/started","params":{"turn":{"id":"turn-1"}}}'
        echo '{"id":70,"method":"item/fileChange/requestApproval","params":{"itemId":"file"}}'
        read -r reply
        case "$reply" in *decline*) ;; *) exit 4 ;; esac
        echo '{"method":"item/agentMessage/delta","params":{"itemId":"browser","delta":"::brow"}}'
        echo '{"method":"item/agentMessage/delta","params":{"itemId":"browser","delta":"ser-complete{title=\u0022Checked toolbar\u0022}"}}'
        echo '{"method":"item/completed","params":{"item":{"type":"agentMessage","id":"browser","text":"::browser-complete{title=\u0022Checked toolbar\u0022}"}}}'
        echo '{"method":"item/agentMessage/delta","params":{"itemId":"text","delta":"hello"}}'
        echo '{"method":"item/completed","params":{"item":{"type":"agentMessage","id":"text","text":"hello"}}}'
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
                                  model: "codex:gpt-test", effort: "high", mode: .acceptEdits,
                                  prompt: "fixture", images: ["/tmp/fixture.png"]) { method, _, reply in
            approvals.append(method)
            reply(["decision": "decline"])
        }
        var text = ""
        var turnID: String?
        var succeeded = false
        for await event in stream {
            switch event {
            case .codexText(let delta, nil): text += delta
            case .codexTool(let tool): tools.append(tool)
            case .codexTurn(let id): turnID = id
            case .result(let result): succeeded = !result.isError
            default: break
            }
        }
        XCTAssertTrue(succeeded, service.takeError(id) ?? "Missing result")
        XCTAssertEqual(text, "hello")
        XCTAssertEqual(tools.map(\.isError), [false, true])
        XCTAssertEqual(tools.first?.input["arguments"]?["title"]?.stringValue, "Read toolbar")
        XCTAssertNil(tools.first?.input["result"])
        XCTAssertTrue(tools.first?.result?.contains("toolbar result") == true)
        XCTAssertEqual(turnID, "turn-1")
        XCTAssertEqual(approvals, ["item/fileChange/requestApproval"])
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
        XCTAssertNil(window.currentSessionId)
        XCTAssertEqual(window.sessionModel, "codex:gpt-test")
        XCTAssertEqual(window.inputText, "unsent")
        XCTAssertEqual(app.allSessionSummaries.first?.origin, .cliBacked)
    }
}
