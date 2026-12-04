import SwiftUI
import ClarcChatKit
import ClarcCore
import SwiftTerm

// MARK: - TerminalProcess

/// Reference type that manages the lifecycle of a terminal process.
final class TerminalProcess {
    var terminalView: LocalProcessTerminalView?
    private(set) var terminated = false

    func terminate() {
        guard !terminated else { return }
        terminated = true
        (terminalView as? CommandTerminalView)?.onPrompt = nil
        if let terminalView, terminalView.process.running { terminalView.terminate() }
        terminalView = nil
    }

    deinit {
        if let terminalView, terminalView.process.running { terminalView.terminate() }
    }
}

final class InspectorTerminalSessions {
    private var sessions: [UUID: TerminalProcess] = [:]

    func process(for project: UUID) -> TerminalProcess {
        if let existing = sessions[project] { return existing }
        let process = TerminalProcess()
        sessions[project] = process
        return process
    }

    func reset(_ project: UUID) {
        sessions.removeValue(forKey: project)?.terminate()
    }

    func retainProjects(_ ids: [UUID]) {
        for id in Array(sessions.keys) where !ids.contains(id) { reset(id) }
    }
}

/// Observe CLI output only until an empty input prompt appears or the user takes over.
final class CommandTerminalView: LocalProcessTerminalView {
    var onPrompt: (() -> Void)?

    override func dataReceived(slice: ArraySlice<UInt8>) {
        super.dataReceived(slice: slice)
        guard let onPrompt else { return }
        let terminal = getTerminal()
        let cursor = terminal.getCursorLocation()
        guard let line = terminal.getLine(row: cursor.y)?.translateToString(trimRight: true),
              ["❯", "›"].contains(line.trimmingCharacters(in: .whitespaces)),
              cursor.x >= line.count else { return }
        self.onPrompt = nil
        onPrompt()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        onPrompt = nil
        super.insertText(string, replacementRange: replacementRange)
    }

    override func paste(_ sender: Any) {
        onPrompt = nil
        super.paste(sender)
    }
}

// MARK: - EmbeddedTerminalView

struct EmbeddedTerminalView: NSViewRepresentable {

    let executable: String
    let arguments: [String]
    var environment: [String]?
    var currentDirectory: String?
    var onPrompt: (() -> Void)?
    var onProcessTerminated: ((Int32) -> Void)?
    let process: TerminalProcess
    var focusOnAttach = true
    var focusTrigger: UUID? = nil

    func makeNSView(context: Context) -> NSView {
        let tv = process.terminalView ?? startTerminal(context: context)
        let host = NSView(frame: tv.bounds)
        context.coordinator.attach(terminalView: tv)
        tv.processDelegate = context.coordinator
        tv.frame = host.bounds
        tv.autoresizingMask = [.width, .height]
        host.addSubview(tv)
        if focusOnAttach { requestFocus(tv, in: host) }
        return host
    }

    private func startTerminal(context: Context) -> LocalProcessTerminalView {
        let frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        let tv: LocalProcessTerminalView
        if let onPrompt {
            let commandView = CommandTerminalView(frame: frame)
            commandView.onPrompt = onPrompt
            tv = commandView
        } else {
            tv = LocalProcessTerminalView(frame: frame)
        }
        // Starship and other prompts use private-use glyphs from Nerd Fonts.
        for name in ["MapleMono-NF-KR-Regular", "JetBrainsMonoNFM-Regular", "MesloLGS-NF-Regular"] {
            if let font = NSFont(name: name, size: tv.font.pointSize),
               font.coveredCharacterSet.contains(Unicode.Scalar(0xF418)!) {
                tv.font = font
                break
            }
        }

        tv.processDelegate = context.coordinator
        tv.startProcess(
            executable: executable,
            args: arguments,
            environment: resolvedEnvironment(),
            currentDirectory: currentDirectory
        )

        process.terminalView = tv
        return tv
    }

    private func requestFocus(_ tv: LocalProcessTerminalView, in host: NSView) {
        DispatchQueue.main.async { [weak host, weak tv] in
            guard let host, let tv, tv.superview === host else { return }
            host.window?.makeFirstResponder(tv)
        }
    }

    func updateNSView(_ host: NSView, context: Context) {
        if let focus = focusTrigger, focus != context.coordinator.lastFocusTrigger,
           let tv = process.terminalView {
            context.coordinator.lastFocusTrigger = focus
            requestFocus(tv, in: host)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTerminated: onProcessTerminated)
    }

    /// Build an environment array that guarantees UTF-8 locale so Korean and other
    /// multibyte characters render correctly in the terminal.
    private func resolvedEnvironment() -> [String] {
        // Start from SwiftTerm's defaults (TERM=xterm-256color, COLORTERM=truecolor)
        // to preserve color support, then override LANG/LC_CTYPE for UTF-8.
        let base = environment ?? Terminal.getEnvironmentVariables(termName: "xterm-256color")
        var env: [String: String] = [:]
        for entry in base {
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            env[String(parts[0])] = String(parts[1])
        }
        if env["LANG"] == nil || !(env["LANG"]?.hasSuffix("UTF-8") ?? false) {
            env["LANG"] = "en_US.UTF-8"
        }
        env["LC_CTYPE"] = "UTF-8"
        return env.map { "\($0.key)=\($0.value)" }
    }

    final class Coordinator: NSObject, LocalProcessTerminalViewDelegate {
        nonisolated(unsafe) let onTerminated: ((Int32) -> Void)?
        nonisolated(unsafe) var lastFocusTrigger: UUID? = nil
        private weak var terminalView: LocalProcessTerminalView?
        nonisolated(unsafe) private var themeObserver: NSObjectProtocol?

        nonisolated init(onTerminated: ((Int32) -> Void)?) {
            self.onTerminated = onTerminated
        }

        deinit {
            if let observer = themeObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        /// Applies the current theme to the terminal and keeps it in sync with later
        /// theme switches.
        func attach(terminalView: LocalProcessTerminalView) {
            self.terminalView = terminalView
            applyTheme(to: terminalView)
            registerThemeObserver()
        }

        private func registerThemeObserver() {
            guard themeObserver == nil else { return }
            themeObserver = NotificationCenter.default.addObserver(
                forName: .clarcThemeDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let tv = self.terminalView else { return }
                    self.applyTheme(to: tv)
                }
            }
        }

        private func applyTheme(to tv: LocalProcessTerminalView) {
            let themeColors = ThemeStore.shared.colors
            let background = NSColor(themeColors.codeBackground)
                .usingColorSpace(.sRGB) ?? NSColor.black
            let foreground = NSColor(themeColors.textPrimary)
                .usingColorSpace(.sRGB) ?? NSColor.white

            tv.nativeBackgroundColor = background
            tv.nativeForegroundColor = foreground

            // The native color setters only push the colors into the terminal engine.
            // The backing layer and the cached text attributes have to be refreshed
            // explicitly so an already-running terminal repaints with the new theme.
            tv.layer?.backgroundColor = background.cgColor
            tv.colorChanged(source: tv.getTerminal(), idx: nil)
            tv.needsDisplay = true
        }

        nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
        nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
            // The pinned SwiftTerm fork forwards the raw waitpid status on macOS.
            guard let status = exitCode else { onTerminated?(-1); return }
            let signal = status & 0x7f
            onTerminated?(signal == 0 ? (status >> 8) & 0xff : 128 + signal)
        }
    }
}

// MARK: - Interactive Terminal Popup

struct InteractiveTerminalPopup: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.dismiss) private var environmentDismiss
    let state: InteractiveTerminalState
    @State private var exitCode: Int32?
    @State private var commandSent = false
    @State private var process = TerminalProcess()
    @State private var submission: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 8) {
                if let provider = state.provider {
                    ProviderMark(provider, size: ClaudeTheme.size(15))
                } else {
                    Image(systemName: "terminal")
                        .foregroundStyle(ClaudeTheme.accent)
                }
                Text(state.title)
                    .font(.system(size: ClaudeTheme.size(13), weight: .medium, design: .monospaced))
                    .foregroundStyle(ClaudeTheme.textPrimary)

                Spacer()

                if let command = state.initialCommand, !commandSent, exitCode == nil {
                    Button("Send " + command) {
                        sendInitialCommand()
                    }
                }

                if let exitCode {
                    HStack(spacing: 4) {
                        Image(systemName: exitCode == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(exitCode == 0 ? ClaudeTheme.statusSuccess : ClaudeTheme.statusError)
                        Text(exitCode == 0 ? "exit 0" : "exit \(exitCode)")
                            .font(.system(size: ClaudeTheme.size(12), design: .monospaced))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                    }
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("w", modifiers: .command)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            ClaudeThemeDivider()

            // Terminal
            EmbeddedTerminalView(
                executable: state.executable,
                arguments: state.arguments,
                environment: state.environment,
                currentDirectory: state.currentDirectory,
                onPrompt: state.initialCommand == nil ? nil : { sendInitialCommand() },
                onProcessTerminated: { code in
                    Task { @MainActor in
                        exitCode = code
                    }
                },
                process: process
            )
            .padding(8)
            .background(ClaudeTheme.codeBackground)
            .frame(minHeight: 240)
        }
        .frame(minWidth: 520, idealWidth: 900, minHeight: 320, idealHeight: 640)
        .background(ClaudeTheme.surfaceElevated)
        .interactiveDismissDisabled()
        .onDisappear {
            submission?.cancel()
            process.terminate()
        }
    }

    private func sendInitialCommand() {
        guard !commandSent, exitCode == nil, let command = state.initialCommand,
              let tv = process.terminalView, tv.process.running else { return }
        (tv as? CommandTerminalView)?.onPrompt = nil
        commandSent = true
        tv.window?.makeFirstResponder(tv)
        tv.send(data: Array(command.utf8)[...])
        submission = Task { @MainActor in
            // Send Return separately so a TUI can finish processing the paste.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, tv.process.running else { return }
            tv.send(data: [13])
        }
    }

    private func dismiss() {
        submission?.cancel()
        process.terminate()
        if windowState.interactiveTerminal?.id == state.id {
            appState.dismissInteractiveTerminal(exitCode: exitCode, in: windowState)
        } else {
            environmentDismiss()
        }
    }
}
