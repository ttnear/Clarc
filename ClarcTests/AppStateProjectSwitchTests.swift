import XCTest
import ClarcCore
@testable import Clarc

@MainActor
final class AppStateProjectSwitchTests: XCTestCase {

    private var appState: AppState!
    private var window: WindowState!

    override func setUp() async throws {
        appState = AppState()
        window = WindowState()
    }

    override func tearDown() async throws {
        appState = nil
        window = nil
    }

    // MARK: - selectProject: basic navigation

    func testClaudeMaintenanceReadsUpdatedVersionAndReportsFailures() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("claude")
        let fixture = """
        #!/bin/sh
        case "$1" in
          --version) echo "$(cat "$0.version") (Claude Code)" ;;
          update) if [ -f "$0.fail" ]; then echo "update denied" >&2; exit 1; fi
                  echo "2.0.0" > "$0.version" ;;
          *) exit 2 ;;
        esac
        """
        try fixture.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try "1.0.0".write(to: binary.appendingPathExtension("version"), atomically: true, encoding: .utf8)
        let state = AppState(cliDirectory: directory)
        await state.checkCLIVersion(for: .claude)
        XCTAssertEqual(state.claudeVersion, "1.0.0")
        await state.checkCLIVersion(for: .claude, update: true)
        XCTAssertEqual(state.claudeVersion, "2.0.0")
        try Data().write(to: binary.appendingPathExtension("fail"))
        await state.checkCLIVersion(for: .claude, update: true)
        XCTAssertEqual(state.cliMaintenanceMessages[.claude], "update denied")
        XCTAssertNil(state.cliMaintenanceMessages[.openAI])
        XCTAssertTrue(state.busyCLIProviders.isEmpty)
    }

    func testSelectProject_updatesSelectedProject() {
        let projectA = makeProject("A")
        let projectB = makeProject("B")
        appState.projects = [projectA, projectB]
        window.selectedProject = projectA

        appState.selectProject(projectB, in: window)

        XCTAssertEqual(window.selectedProject?.id, projectB.id)
    }

    func testSelectProject_clearsCurrentSessionId() {
        let projectA = makeProject("A")
        let projectB = makeProject("B")
        appState.projects = [projectA, projectB]
        window.selectedProject = projectA
        window.currentSessionId = "old-session"

        appState.selectProject(projectB, in: window)

        XCTAssertNil(window.currentSessionId)
    }

    func testSelectProject_sameProject_isNoOp() {
        let projectA = makeProject("A")
        appState.projects = [projectA]
        window.selectedProject = projectA
        window.currentSessionId = "sentinel"

        appState.selectProject(projectA, in: window)

        // Early return: nothing should change
        XCTAssertEqual(window.currentSessionId, "sentinel")
    }

    // MARK: - selectProject: sessionStates cleanup (core behaviour under test)

    func testSelectProject_removesNonStreamingSessionStates() {
        let projectA = makeProject("A")
        let projectB = makeProject("B")
        appState.projects = [projectA, projectB]
        window.selectedProject = projectA

        var idle = SessionStreamState()
        idle.isStreaming = false
        appState.sessionStates["idle-key"] = idle

        appState.selectProject(projectB, in: window)

        XCTAssertNil(appState.sessionStates["idle-key"],
                     "Non-streaming state should be evicted on project switch")
    }

    func testSelectProject_preservesStreamingSessionStates() {
        let projectA = makeProject("A")
        let projectB = makeProject("B")
        appState.projects = [projectA, projectB]
        window.selectedProject = projectA

        var bg = SessionStreamState()
        bg.isStreaming = true
        appState.sessionStates["bg-stream"] = bg

        appState.selectProject(projectB, in: window)

        XCTAssertNotNil(appState.sessionStates["bg-stream"],
                        "In-flight streaming state must survive project switch")
    }

    func testSelectProject_removesMultipleIdleStates_inOnePass() {
        let projectA = makeProject("A")
        let projectB = makeProject("B")
        appState.projects = [projectA, projectB]
        window.selectedProject = projectA

        for i in 0..<5 {
            var state = SessionStreamState()
            state.isStreaming = false
            appState.sessionStates["idle-\(i)"] = state
        }
        var streaming = SessionStreamState()
        streaming.isStreaming = true
        appState.sessionStates["live"] = streaming

        appState.selectProject(projectB, in: window)

        let idleCount = (0..<5).filter { appState.sessionStates["idle-\($0)"] != nil }.count
        XCTAssertEqual(idleCount, 0)
        XCTAssertNotNil(appState.sessionStates["live"])
    }

    // MARK: - isForegroundStream: ownership of the window after navigation

    func testIsForegroundStream_currentlyViewedSession_isForeground() {
        window.currentSessionId = "pending-X"

        XCTAssertTrue(appState.isForegroundStream("pending-X", in: window),
                      "A stream whose key matches the viewed session is foreground")
    }

    func testIsForegroundStream_backgroundStreamAfterProjectSwitch_isNotForeground() {
        // A new-session stream started with key "pending-X". The user then switched
        // projects (or hit New Chat), which detaches the stream and clears
        // currentSessionId to nil. The backgrounded stream must NOT be treated as
        // foreground just because the window now shows a fresh-chat screen — otherwise
        // it hijacks the window and the old project's messages bleed into the new one.
        window.currentSessionId = nil

        XCTAssertFalse(appState.isForegroundStream("pending-X", in: window),
                       "A backgrounded stream must not own a window that navigated away")
    }

    func testIsForegroundStream_viewingDifferentSession_isNotForeground() {
        window.currentSessionId = "other-session"

        XCTAssertFalse(appState.isForegroundStream("pending-X", in: window),
                       "A stream is not foreground when the window shows a different session")
    }

    // MARK: - Helpers

    private func makeProject(_ name: String) -> Project {
        Project(name: name, path: "/tmp/\(name.lowercased())", gitHubRepo: nil)
    }
}
