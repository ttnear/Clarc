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
        terminalView?.terminate()
        terminalView = nil
    }

    /// Terminates the running shell but keeps the NSView alive so it can be
    /// restarted in place (used by the inspector's reset button).
    func terminateForRestart() {
        terminalView?.terminate()
    }

    deinit {
        terminalView?.terminate()
    }
}

// MARK: - EmbeddedTerminalView

struct EmbeddedTerminalView: NSViewRepresentable {

    let executable: String
    let arguments: [String]
    var environment: [String]?
    var currentDirectory: String?
    var initialCommand: String?
    var onProcessTerminated: ((Int32) -> Void)?
    var process: TerminalProcess?
    var focusTrigger: UUID? = nil
    var resetTrigger: UUID? = nil

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        let tv = LocalProcessTerminalView(frame: .zero)
        // Starship and other prompts use private-use glyphs from Nerd Fonts.
        for name in ["MapleMono-NF-KR-Regular", "JetBrainsMonoNFM-Regular", "MesloLGS-NF-Regular"] {
            if let font = NSFont(name: name, size: tv.font.pointSize),
               font.coveredCharacterSet.contains(Unicode.Scalar(0xF418)!) {
                tv.font = font
                break
            }
        }

        // Apply the active theme and keep following later theme switches.
        context.coordinator.attach(terminalView: tv)

        tv.processDelegate = context.coordinator
        tv.startProcess(
            executable: executable,
            args: arguments,
            environment: resolvedEnvironment(),
            currentDirectory: currentDirectory
        )

        process?.terminalView = tv

        if let cmd = initialCommand {
            pollAndSend(tv: tv, command: cmd)
        }

        // Auto-focus after being added to the window
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            tv.window?.makeFirstResponder(tv)
        }

        return tv
    }

    func updateNSView(_ nsView: LocalProcessTerminalView, context: Context) {
        if let reset = resetTrigger, reset != context.coordinator.lastResetTrigger {
            context.coordinator.lastResetTrigger = reset
            // Restart the shell on the same NSView to avoid recreating the SwiftUI view
            // (recreating would reset split divider positions).
            process?.terminalView = nsView
            DispatchQueue.main.async {
                nsView.startProcess(
                    executable: executable,
                    args: arguments,
                    environment: resolvedEnvironment(),
                    currentDirectory: currentDirectory
                )
                nsView.window?.makeFirstResponder(nsView)
            }
        }

        if let focus = focusTrigger, focus != context.coordinator.lastFocusTrigger {
            context.coordinator.lastFocusTrigger = focus
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
            }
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
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            env[String(parts[0])] = String(parts[1])
        }
        if env["LANG"] == nil || !(env["LANG"]?.hasSuffix("UTF-8") ?? false) {
            env["LANG"] = "en_US.UTF-8"
        }
        env["LC_CTYPE"] = "UTF-8"
        return env.map { "\($0.key)=\($0.value)" }
    }

    private func pollAndSend(tv: LocalProcessTerminalView, command: String, attempt: Int = 0) {
        guard attempt < 30 else { return }
        let proc = process
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard proc?.terminated != true else { return }
            let terminal = tv.getTerminal()
            let firstLine = terminal.getLine(row: 0)?.translateToString(trimRight: true) ?? ""
            if !firstLine.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    guard proc?.terminated != true else { return }
                    // TUI paste detection can consume Return when it arrives in the same burst.
                    tv.send(data: Array(command.utf8)[...])
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        guard proc?.terminated != true else { return }
                        tv.send(data: [13])
                    }
                }
            } else {
                self.pollAndSend(tv: tv, command: command, attempt: attempt + 1)
            }
        }
    }

    final class Coordinator: NSObject, LocalProcessTerminalViewDelegate {
        nonisolated(unsafe) let onTerminated: ((Int32) -> Void)?
        nonisolated(unsafe) var lastFocusTrigger: UUID? = nil
        nonisolated(unsafe) var lastResetTrigger: UUID? = nil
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
            onTerminated?(exitCode ?? -1)
        }
    }
}

// MARK: - Interactive Terminal Popup

struct InteractiveTerminalPopup: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.dismiss) private var environmentDismiss
    let state: InteractiveTerminalState
    @State private var processExited = false
    @State private var exitCode: Int32 = 0
    @State private var process = TerminalProcess()
    @State private var eventMonitor: Any?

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

                if processExited {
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
                initialCommand: state.initialCommand,
                onProcessTerminated: { code in
                    Task { @MainActor in
                        exitCode = code
                        processExited = true
                    }
                },
                process: process
            )
            .padding(8)
            .background(ClaudeTheme.codeBackground)
            .frame(minHeight: 700)
        }
        .frame(minWidth: 800, idealWidth: 900, minHeight: 760, idealHeight: 860)
        .background(ClaudeTheme.surfaceElevated)
        .onAppear {
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                // keyCode 53 = Escape
                if event.keyCode == 53 {
                    dismiss()
                    return nil
                }
                return event
            }
        }
        .onDisappear {
            if let monitor = eventMonitor {
                NSEvent.removeMonitor(monitor)
                eventMonitor = nil
            }
            dismiss()
        }
    }

    private func dismiss() {
        process.terminate()
        if windowState.interactiveTerminal != nil {
            appState.dismissInteractiveTerminal(exitCode: exitCode, in: windowState)
        } else {
            environmentDismiss()
        }
    }
}
