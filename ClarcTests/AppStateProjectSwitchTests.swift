import XCTest
import SwiftUI
import ClarcChatKit
import ClarcCore
@testable import Clarc

@MainActor
final class AppStateProjectSwitchTests: XCTestCase {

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

    func testCompactionStaysWithItsTurnAcrossRepeatedEventsAndReload() {
        var state = SessionStreamState()
        let question = ChatMessage(role: .user, content: "First")
        state.committedMessages = [question]
        state.recordCompaction()
        state.recordCompaction()
        XCTAssertEqual(state.allMessages.map(\.isCompactBoundary), [true, false])
        state.committedMessages = state.allMessages
        state.committedMessages.append(ChatMessage(role: .assistant, content: "Reply"))
        state.committedMessages.append(ChatMessage(role: .user, content: "Next"))
        state.recordCompaction()
        XCTAssertEqual(state.allMessages.map(\.isCompactBoundary), [true, false, false, true, false])
    }

    func testReloadRemovesRepeatedSavedMarkerEvenAcrossMessages() {
        let marker = ChatMessage(role: .assistant, content: "Compact", isCompactBoundary: true)
        let reply = ChatMessage(role: .assistant, content: "Reply")
        XCTAssertEqual(appState.cleanLoadedMessages([marker, reply, marker]).map(\.id), [marker.id, reply.id])
    }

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

    func testStopKeepsBufferedAnswerAndDraft() async {
        let key = "session"
        window.currentSessionId = key
        window.inputText = "Follow-up draft"
        let attachment = Attachment(type: .text, name: "draft.txt")
        window.attachments = [attachment]
        var state = SessionStreamState()
        state.activeStreamId = UUID()
        state.isStreaming = true
        state.committedMessages = [ChatMessage(role: .user, content: "Question")]
        state.streamingTail = StreamingTail()
        state.streamingTail?.textDeltaBuffer = "Partial answer"
        appState.sessionStates[key] = state

        await appState.cancelStreaming(in: window)

        let messages = appState.sessionStates[key]?.allMessages ?? []
        XCTAssertEqual(messages.map(\.content), ["Question", "Partial answer"])
        XCTAssertEqual(messages.last?.isResponseComplete, false)
        XCTAssertEqual(messages.last?.isStreaming, false)
        XCTAssertEqual(window.inputText, "Follow-up draft")
        XCTAssertEqual(window.attachments.map(\.id), [attachment.id])
        XCTAssertFalse(appState.isStreaming(in: window))
    }

    func testStopBeforeFirstReplyKeepsQuestionInPendingConversation() async {
        let key = "pending-" + UUID().uuidString
        window.currentSessionId = key
        window.insertPendingPlaceholder(key)
        var state = SessionStreamState()
        state.activeStreamId = UUID()
        state.isStreaming = true
        state.committedMessages = [ChatMessage(role: .user, content: "Question")]
        appState.sessionStates[key] = state

        await appState.cancelStreaming(in: window)

        XCTAssertEqual(window.currentSessionId, key)
        XCTAssertTrue(window.pendingPlaceholderIds.contains(key))
        XCTAssertEqual(appState.sessionStates[key]?.allMessages.map(\.content), ["Question"])
        XCTAssertTrue(window.inputText.isEmpty)
    }

    // MARK: - selectProject: basic navigation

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

    func testProjectSwitchPreservesChatDisplayedInAnotherWindow() {
        let otherWindow = WindowState()
        let project = makeProject("Shared")
        appState.selectProject(project, in: otherWindow)
        otherWindow.currentSessionId = "open-chat"
        var chat = SessionStreamState()
        chat.committedMessages = [ChatMessage(role: .user, content: "Still visible")]
        appState.sessionStates["open-chat"] = chat

        appState.selectProject(makeProject("Other"), in: window)

        XCTAssertEqual(appState.messages(in: otherWindow).map(\.content), ["Still visible"])
    }

    func testOtherProjectHistorySelectsChatBeforeDiskLoad() {
        let project = makeProject("History")
        appState.projects = [project]
        let session = ChatSession(id: "history-chat", projectId: project.id, title: "History", origin: .codex)
        appState.allSessionSummaries = [session.summary]

        appState.selectSession(id: session.id, in: window)

        XCTAssertEqual(window.selectedProject?.id, project.id)
        XCTAssertEqual(window.currentSessionId, session.id)
        window.cancelSessionSwitchTask()
    }

    func testCrossProjectHistoryRestoresDraftQueueAndAttachmentsToTheirChat() {
        let first = makeProject("First")
        let second = makeProject("Second")
        let a = ChatSession(id: "a", projectId: first.id, origin: .codex)
        let b = ChatSession(id: "b", projectId: second.id, origin: .codex)
        appState.projects = [first, second]
        appState.allSessionSummaries = [a.summary, b.summary]
        appState.selectSession(id: a.id, in: window)
        window.inputText = "Follow up on A"
        window.addAttachment(Attachment(type: .text, name: "A.txt"))
        window.enqueueMessage(text: "Queued for A", attachments: [])

        appState.selectSession(id: b.id, in: window)
        XCTAssertTrue(window.inputText.isEmpty)
        XCTAssertTrue(window.attachments.isEmpty)
        XCTAssertTrue(window.messageQueue.isEmpty)

        appState.selectSession(id: a.id, in: window)
        XCTAssertEqual(window.inputText, "Follow up on A")
        XCTAssertEqual(window.attachments.map(\.name), ["A.txt"])
        XCTAssertEqual(window.messageQueue.map(\.text), ["Queued for A"])
        window.cancelSessionSwitchTask()
    }

    func testChatObservationReleasesClosedWindow() {
        weak var closedWindow: WindowState?
        weak var closedBridge: ChatBridge?
        do {
            let temporaryWindow = WindowState()
            let bridge = ChatBridge()
            appState.setupChatBridge(bridge, for: temporaryWindow)
            closedWindow = temporaryWindow
            closedBridge = bridge
        }
        XCTAssertNil(closedWindow)
        XCTAssertNil(closedBridge)
    }

    func testTerminalSendsInitialCommandOnlyOnceAtAnEmptyPrompt() {
        let terminal = CommandTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        var sends = 0
        terminal.onPrompt = { sends += 1 }
        terminal.dataReceived(slice: Array("Starting CLI...\r\n❯ existing input".utf8)[...])
        XCTAssertEqual(sends, 0)
        terminal.dataReceived(slice: Array("\r\n❯ ".utf8)[...])
        terminal.dataReceived(slice: Array("\r\n❯ ".utf8)[...])
        XCTAssertEqual(sends, 1)
    }

    func testTerminalCloseReportsCancellationAndExitIndependently() async throws {
        window.selectedProject = Project(name: "Terminal", path: "/tmp")
        for (code, result, failed): (Int32?, String, Bool) in [
            (nil, "Terminal closed by user", false),
            (0, "Terminal exited with code 0", false),
            (7, "Terminal exited with code 7", true)
        ] {
            await appState.runTerminalCommand("true", in: window)
            appState.dismissInteractiveTerminal(exitCode: code, in: window)
            let call = try XCTUnwrap(appState.messages(in: window).last?.toolCalls.first)
            XCTAssertEqual(call.result, result)
            XCTAssertEqual(call.isError, failed)
        }
    }

    func testClosingTerminalAfterProjectSwitchDoesNotWriteToAnotherDraft() async {
        window.selectedProject = Project(name: "Original", path: "/tmp")
        await appState.runTerminalCommand("true", in: window)
        window.selectedProject = Project(name: "Other", path: "/")
        appState.dismissInteractiveTerminal(exitCode: nil, in: window)
        XCTAssertTrue(appState.messages(in: window).isEmpty)
    }

    func testTerminalRemountKeepsShellAndReportsActualExitCode() async throws {
        let sessions = InspectorTerminalSessions()
        let project = UUID()
        let other = UUID()
        let process = sessions.process(for: project)
        let otherProcess = sessions.process(for: other)
        XCTAssertFalse(otherProcess === process)
        XCTAssertNil(otherProcess.terminalView)

        var result: Int32?
        let view = EmbeddedTerminalView(executable: "/bin/sh", arguments: ["-i"],
                                        currentDirectory: "/tmp", onProcessTerminated: { result = $0 },
                                        process: process, focusOnAttach: false)
        let host = NSHostingView(rootView: AnyView(view))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        host.layoutSubtreeIfNeeded()
        let terminal = try XCTUnwrap(process.terminalView)
        let pid = terminal.process.shellPid
        XCTAssertGreaterThan(pid, 0)
        terminal.send(data: Array("CLARC_TEST_EXIT=7\n".utf8)[...])
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        host.rootView = AnyView(view)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(terminal === process.terminalView)
        XCTAssertEqual(process.terminalView?.process.shellPid, pid)
        terminal.send(data: Array("exit \"$CLARC_TEST_EXIT\"\n".utf8)[...])
        for _ in 0..<100 where result == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(result, 7)
        sessions.retainProjects([other])
        XCTAssertTrue(process.terminated)
        XCTAssertTrue(sessions.process(for: other) === otherProcess)
        XCTAssertFalse(sessions.process(for: project) === process)
    }

    func testTerminalShortcutKeepsInteractiveInputAfterCommandFailure() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        window.selectedProject = Project(name: "Shortcut", path: folder.path)
        let command = "mkdir work && cd work && export ANSWER='two words' && echo once >> ran; false"
        await appState.runTerminalCommand(command, in: window)
        let launch = try XCTUnwrap(window.interactiveTerminal)
        XCTAssertNil(launch.initialCommand)
        // Give interactive zsh its own PTY, as the terminal popup does.
        let ready = folder.appendingPathComponent("ready")
        try "if [[ ! -o login ]]; then touch \"$ZDOTDIR/ready\"; fi".write(
            to: folder.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        shell.arguments = ["-q", "/dev/null", launch.executable] + launch.arguments
        shell.currentDirectoryURL = URL(fileURLWithPath: try XCTUnwrap(launch.currentDirectory))
        shell.environment = ["ZDOTDIR": folder.path, "PATH": "/usr/bin:/bin", "TERM": "xterm"]
        let input = Pipe()
        shell.standardInput = input
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        defer {
            try? input.fileHandleForWriting.close()
            if shell.isRunning { shell.terminate() }
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
        let followUp = #"printf '%s' "$ANSWER" > result.txt"#
        try input.fileHandleForWriting.write(contentsOf: Data((followUp + "\nexit\n").utf8))
        for _ in 0..<100 where shell.isRunning {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(shell.isRunning)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("work/ran"), encoding: .utf8), "once\n")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("work/result.txt"), encoding: .utf8), "two words")
    }

    func testFileBrowserLoadsOneLevelAndSearchesCollapsedFolders() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: folder.appendingPathComponent("Example.swift"))
        try Data().write(to: root.appendingPathComponent(".hidden"))

        let first = try await FileNode.children(at: root.path, hidden: false)
        XCTAssertEqual(first.map(\.name), ["Sources"])
        let expanded = try await FileNode.children(at: folder.path, hidden: false)
        XCTAssertEqual(expanded.map(\.name), ["Example.swift"])

        let deep = folder.appendingPathComponent("One/Two/Three/Four/Five")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data().write(to: deep.appendingPathComponent("DeepExample.swift"))
        try FileManager.default.createSymbolicLink(at: deep.appendingPathComponent("cycle"), withDestinationURL: root)
        let index = try await FileSearchIndex.build(path: root.path, hidden: true)
        let matches = try await index.matches("EXAMPLE")
        XCTAssertEqual(Set(matches.map(\.name)), ["Example.swift", "DeepExample.swift"])
        XCTAssertNil(index.firstFailure)
        XCTAssertTrue(index.files.contains { $0.name == ".hidden" })

        let missing = root.appendingPathComponent("Moved")
        do {
            _ = try await FileNode.children(at: missing.path, hidden: false)
            XCTFail("A missing folder must produce a read error.")
        } catch {}
        let unavailable = try await FileSearchIndex.build(path: missing.path, hidden: false)
        XCTAssertNotNil(unavailable.firstFailure)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let retried = try await FileNode.children(at: missing.path, hidden: false)
        XCTAssertTrue(retried.isEmpty)
    }

    func testFilePreviewKeepsExternalEditsAndSupportsSavingDraftAsCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("source.swift")
        try Data("before".utf8).write(to: file)
        let opened = try await FilePreviewSnapshot.read(file)
        let saved = try await FilePreviewSnapshot.save("after", url: file, original: opened.bytes)
        XCTAssertEqual(saved.text, "after")
        try Data("other".utf8).write(to: file)
        do {
            _ = try await FilePreviewSnapshot.save("draft", url: file, original: saved.bytes)
            XCTFail("A stale editor must not overwrite external changes.")
        } catch FileInspectorError.changed {}
        XCTAssertEqual(try Data(contentsOf: file), Data("other".utf8))
        let copy = folder.appendingPathComponent("copy.swift")
        try await FilePreviewSnapshot.writeCopy("draft", to: copy)
        XCTAssertEqual(try Data(contentsOf: copy), Data("draft".utf8))

        try Data(repeating: 97, count: 200_000).write(to: file)
        let large = try await FilePreviewSnapshot.read(file)
        XCTAssertFalse(large.showsGutter)
        XCTAssertEqual(large.displayText.length, 200_000)
        let markdown = folder.appendingPathComponent("README.md")
        try Data("# Title".utf8).write(to: markdown)
        let document = try await FilePreviewSnapshot.read(markdown)
        XCTAssertFalse(document.showsGutter)
    }

    func testNewChatDraftRemainsWithItsProject() {
        let first = makeProject("First")
        appState.selectProject(first, in: window)
        window.inputText = "First project draft"
        appState.selectProject(makeProject("Second"), in: window)
        XCTAssertTrue(window.inputText.isEmpty)
        appState.selectProject(first, in: window)
        XCTAssertEqual(window.inputText, "First project draft")
    }

    func testHistoryOpensBackupOnlyConversationAndPrefersCanonicalCopy() async throws {
        let store = appState.persistence
        let project = UUID()
        let id = UUID().uuidString
        let original = ChatSession(id: id, projectId: project, messages: [.init(role: .user, content: "Saved")], origin: .codex)
        try await store.saveSession(original)
        let url = store.legacySessionURL(projectId: project, sessionId: id)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let backup = url.deletingPathExtension().appendingPathExtension("corrupted-1.corrupted-2.json")
        try FileManager.default.moveItem(at: url, to: backup)
        let summaries = await store.loadLegacySessions(for: project)
        XCTAssertEqual(summaries.map(\.id), [id])
        let reopened = await store.loadFullSession(summary: try XCTUnwrap(summaries.first), cwd: "/tmp")
        XCTAssertEqual(reopened?.messages.map(\.content), ["Saved"])

        var newer = original
        newer.messages.append(.init(role: .assistant, content: "New"))
        try await store.saveSession(newer)
        let canonical = await store.loadLegacySessions(for: project)
        XCTAssertEqual(canonical.count, 1)
        XCTAssertEqual(store.loadLegacySessionSync(projectId: project, sessionId: id)?.messages.count, 2)
        try await store.deleteSession(projectId: project, sessionId: id, origin: .codex, cwd: nil)
        let remaining = await store.loadLegacySessions(for: project)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testGlobalHistoryOnlyReadsRegisteredProjects() async throws {
        let active = UUID()
        let removed = UUID()
        for project in [active, removed] {
            let session = ChatSession(id: UUID().uuidString, projectId: project, origin: .codex)
            try await appState.persistence.saveSession(session)
        }
        defer {
            for project in [active, removed] {
                let directory = appState.persistence.legacySessionURL(projectId: project, sessionId: "").deletingLastPathComponent()
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let summaries = await appState.persistence.loadLegacySessions(for: [active])
        XCTAssertEqual(summaries.map(\.projectId), [active])
    }

    func testNotificationRestoresSessionStateInCurrentProject() {
        let project = makeProject("Current")
        let chat = ChatSession(id: "notification-chat", projectId: project.id, origin: .codex)
        appState.allSessionSummaries = [chat.summary]
        appState.selectProject(project, in: window)
        appState.handleNotificationTap(projectId: project.id, sessionId: chat.id, mainWindow: window)
        XCTAssertEqual(window.currentSessionId, chat.id)
        XCTAssertNotNil(appState.sessionStates[chat.id])
        window.cancelSessionSwitchTask()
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
