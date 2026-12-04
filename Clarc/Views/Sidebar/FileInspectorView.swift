import SwiftUI
import AppKit
import ClarcCore

/// Inspector panel for file preview with syntax highlighting
struct FileInspectorView: View {
    let filePath: String
    let fileName: String
    @State private var snapshot: FilePreviewSnapshot?
    private var content: String? { snapshot?.text }
    @State private var saveConflict = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var isCopied = false
    @State private var isEditing = false
    @State private var editingContent = ""
    @State private var isSaving = false
    @State private var saveError: String?
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    @State private var showDiscardConfirmation = false
    @State private var closeAfterDiscard = false

    private var isDirty: Bool {
        isEditing && editingContent != (content ?? "")
    }

    var body: some View {
        let screen = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let width = min(1280, screen.width * 0.9)
        let height = min(860, screen.height * 0.82)
        VStack(spacing: 0) {
            header
            ClaudeThemeDivider()

            if isLoading {
                loadingView
            } else if let error = errorMessage {
                errorView(error)
            } else if isEditing {
                editingView
            } else if let snapshot {
                if fileExtension == "md" || fileExtension == "markdown" {
                    MarkdownPreviewView(content: snapshot.text)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    codeContentView(snapshot)
                }
            }
        }
        .frame(minWidth: min(880, width), idealWidth: width, maxWidth: .infinity,
               minHeight: min(560, height), idealHeight: height, maxHeight: .infinity)
        .presentationSizing(.fitted)
        .background(ClaudeTheme.background)
        .background {
            Button("") { leaveEditor(close: !isEditing) }
            .keyboardShortcut(.escape, modifiers: [])
            .opacity(0)
            .allowsHitTesting(false)
        }
        .interactiveDismissDisabled(isDirty || isSaving)
        .alert("Discard changes?", isPresented: $showDiscardConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Discard", role: .destructive) {
                isEditing = false
                if closeAfterDiscard { windowState.inspectorFile = nil }
            }
        }
        .task(id: filePath) {
            isEditing = false
            editingContent = ""
            saveError = nil
            await loadFile()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: iconForExtension)
                .font(.system(size: ClaudeTheme.size(13)))
                .foregroundStyle(iconColorForExtension)

            Text(fileName)
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold, design: .monospaced))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            Text(languageLabel)
                .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                .foregroundStyle(ClaudeTheme.textTertiary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(ClaudeTheme.surfaceSecondary, in: Capsule())

            if isEditing {
                Button("Cancel") { leaveEditor(close: false) }
                    .disabled(isSaving)
                Button("Save") { Task { await saveFile() } }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!isDirty || isSaving)
            } else if let content {
                Button {
                    editingContent = content
                    isEditing = true
                } label: {
                    Image(systemName: "pencil")
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit")
                .help("Edit")
            }

            if let content, !isEditing {
                Button {
                    copyToClipboard(content, feedback: $isCopied)
                } label: {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: ClaudeTheme.size(12)))
                        .foregroundStyle(isCopied ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
                }
                .buttonStyle(.borderless)
                .help(isCopied ? "Copied" : "Copy")
            }

            Button { leaveEditor(close: true) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .frame(width: 22, height: 22)
                    .background(ClaudeTheme.surfaceSecondary, in: Circle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Close")
            .focusable(false)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ClaudeTheme.surfacePrimary)
    }

    // MARK: - Content

    private func codeContentView(_ snapshot: FilePreviewSnapshot) -> some View {
        CodeTextRenderer(content: snapshot.displayText, showsGutter: snapshot.showsGutter)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ClaudeTheme.codeBackground)
    }

    private var editingView: some View {
        VStack(spacing: 0) {
            if let error = saveError {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: ClaudeTheme.size(11)))
                    Text(error)
                        .font(.system(size: ClaudeTheme.size(11)))
                    if saveConflict {
                        Button("Save a Copy…") { Task { await saveCopy() } }
                            .disabled(isSaving)
                    }
                }
                .foregroundStyle(ClaudeTheme.statusError)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ClaudeTheme.statusError.opacity(0.1))
                ClaudeThemeDivider()
            }
            TextEditor(text: $editingContent)
                .disabled(isSaving)
                .font(.system(size: ClaudeTheme.size(12), design: .monospaced))
                .scrollContentBackground(.hidden)
                .background(ClaudeTheme.codeBackground)
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .padding(.vertical, 8)
        }
        .background(ClaudeTheme.codeBackground)
    }

    private var loadingView: some View {
        VStack {
            Spacer()
            ProgressView().controlSize(.small)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: ClaudeTheme.size(24)))
                .foregroundStyle(ClaudeTheme.statusWarning)
            Text(message)
                .font(.system(size: ClaudeTheme.size(13)))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - File Saving

    private func leaveEditor(close: Bool) {
        guard !isSaving else { return }
        if isDirty {
            closeAfterDiscard = close
            showDiscardConfirmation = true
        } else if close {
            windowState.inspectorFile = nil
        } else {
            isEditing = false
        }
    }

    private func saveFile() async {
        guard isDirty, !isSaving, let snapshot else { return }
        isSaving = true
        defer { isSaving = false }
        saveError = nil
        saveConflict = false
        do {
            self.snapshot = try await FilePreviewSnapshot.save(
                editingContent, url: URL(fileURLWithPath: filePath), original: snapshot.bytes)
            isEditing = false
        } catch FileInspectorError.changed {
            saveConflict = true
            saveError = String(localized: "The file changed on disk. Your edits are still here.")
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func saveCopy() async {
        let panel = NSSavePanel()
        let originalURL = URL(fileURLWithPath: filePath)
        panel.directoryURL = originalURL.deletingLastPathComponent()
        panel.nameFieldStringValue = originalURL.deletingPathExtension().lastPathComponent + "-copy"
            + (originalURL.pathExtension.isEmpty ? "" : "." + originalURL.pathExtension)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await FilePreviewSnapshot.writeCopy(editingContent, to: url)
            saveError = String(localized: "Copy saved. Your original edit is still open.")
        } catch { saveError = error.localizedDescription }
    }

    private func loadFile() async {
        isLoading = true
        snapshot = nil
        errorMessage = nil
        saveConflict = false
        do {
            let loaded = try await FilePreviewSnapshot.read(URL(fileURLWithPath: filePath))
            try Task.checkCancellation()
            snapshot = loaded
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    // MARK: - Helpers

    private var fileExtension: String {
        (fileName as NSString).pathExtension.lowercased()
    }

    private var languageLabel: String {
        switch fileExtension {
        case "swift": "Swift"
        case "js": "JavaScript"
        case "jsx": "JSX"
        case "ts": "TypeScript"
        case "tsx": "TSX"
        case "json": "JSON"
        case "md": "Markdown"
        case "html": "HTML"
        case "css": "CSS"
        case "py": "Python"
        case "go": "Go"
        case "rs": "Rust"
        case "yaml", "yml": "YAML"
        case "sh", "bash", "zsh": "Shell"
        default: fileExtension.isEmpty ? "File" : fileExtension.uppercased()
        }
    }

    private var iconForExtension: String {
        FileNode(id: "", name: fileName, isDirectory: false).icon
    }

    private var iconColorForExtension: Color {
        FileNode(id: "", name: fileName, isDirectory: false).iconColor
    }
}

enum FileInspectorError: LocalizedError {
    case tooLarge, binary, changed

    var errorDescription: String? {
        switch self {
        case .tooLarge: String(localized: "File is too large (>5MB)")
        case .binary: String(localized: "Binary file — preview not available")
        case .changed: String(localized: "The file changed on disk. Your edits are still here.")
        }
    }
}

// The attributed string is immutable once constructed and shared with the UI.
nonisolated struct FilePreviewSnapshot: @unchecked Sendable {
    let bytes: Data
    let text: String
    let displayText: NSAttributedString
    let showsGutter: Bool

    private init(bytes: Data, url: URL) throws {
        guard let text = String(data: bytes, encoding: .utf8) else { throw FileInspectorError.binary }
        self.bytes = bytes
        self.text = text
        let ext = url.pathExtension.lowercased()
        showsGutter = ext != "md" && ext != "markdown" && bytes.count <= 128 * 1024
            && bytes.lazy.filter { $0 == 10 }.prefix(2000).count < 2000
        displayText = showsGutter
            ? NSAttributedString(attributedString: SyntaxHighlighter.highlightNS(text, language: ext))
            : NSAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                                                           .foregroundColor: NSColor.labelColor])
    }

    @concurrent
    static func read(_ url: URL) async throws -> Self {
        let bytes = try readBytes(url, limit: 5_000_001)
        guard bytes.count <= 5_000_000 else { throw FileInspectorError.tooLarge }
        return try Self(bytes: bytes, url: url)
    }

    @concurrent
    static func save(_ text: String, url: URL, original: Data) async throws -> Self {
        let bytes = Data(text.utf8)
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
            do {
                guard try readBytes(target, limit: original.count + 1) == original else {
                    throw FileInspectorError.changed
                }
                try bytes.write(to: target, options: .atomic)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                writeError = FileInspectorError.changed
            } catch { writeError = error }
        }
        if let error = writeError ?? coordinationError { throw error }
        return try Self(bytes: bytes, url: url)
    }

    private static func readBytes(_ url: URL, limit: Int) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var bytes = Data()
        while bytes.count < limit,
              let chunk = try file.read(upToCount: min(256 * 1024, limit - bytes.count)),
              !chunk.isEmpty {
            try Task.checkCancellation()
            bytes.append(chunk)
        }
        return bytes
    }

    @concurrent
    static func writeCopy(_ text: String, to url: URL) async throws {
        try Data(text.utf8).write(to: url, options: .withoutOverwriting)
    }
}

// MARK: - NSTextView-based Code Renderer (TextKit2)

private struct CodeTextRenderer: NSViewRepresentable {
    let content: NSAttributedString
    let showsGutter: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.height]
        textView.textContainerInset = NSSize(width: 0, height: 10)
        textView.isEditable = false
        textView.isSelectable = true
        textView.allowsUndo = false
        textView.usesFontPanel = false
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false

        if let container = textView.textContainer {
            container.widthTracksTextView = false
            container.heightTracksTextView = false
            container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            container.lineFragmentPadding = 0
        }

        scrollView.documentView = textView
        context.coordinator.attach(textView: textView, content: content, showsGutter: showsGutter)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.update(textView: textView, content: content, showsGutter: showsGutter)
    }

    final class Coordinator {
        private weak var textView: NSTextView?
        private var showsGutter = true
        private var lastContent: NSAttributedString = NSAttributedString()
        nonisolated(unsafe) private var themeObserver: NSObjectProtocol?

        deinit {
            if let observer = themeObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func attach(textView: NSTextView, content: NSAttributedString, showsGutter: Bool) {
            self.showsGutter = showsGutter
            self.textView = textView
            apply(content: content, to: textView)
            registerThemeObserver()
        }

        func update(textView: NSTextView, content: NSAttributedString, showsGutter: Bool) {
            self.showsGutter = showsGutter
            if content === lastContent, textView === self.textView { return }
            self.textView = textView
            apply(content: content, to: textView)
        }

        private func registerThemeObserver() {
            guard themeObserver == nil else { return }
            themeObserver = NotificationCenter.default.addObserver(
                forName: .clarcThemeDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let tv = self.textView else { return }
                    self.apply(content: self.lastContent, to: tv)
                }
            }
        }

        private func apply(content: NSAttributedString, to textView: NSTextView) {
            textView.textStorage?.setAttributedString(showsGutter ? Self.buildWithGutter(content: content) : content)
            lastContent = content
        }

        private static func buildWithGutter(content: NSAttributedString) -> NSAttributedString {
            let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            let gutterColor = NSColor(ClaudeTheme.textTertiary).withAlphaComponent(0.6)
            let nsString = content.string as NSString
            let totalLines = max(nsString.components(separatedBy: "\n").count, 1)
            let gutterDigits = max(String(totalLines).count, 2)
            let result = NSMutableAttributedString()
            var lineNumber = 0

            nsString.enumerateSubstrings(
                in: NSRange(location: 0, length: nsString.length),
                options: [.byLines]
            ) { _, substringRange, _, _ in
                lineNumber += 1
                let lineNum = String(lineNumber)
                let prefix = String(repeating: " ", count: max(0, gutterDigits - lineNum.count)) + lineNum + "  "
                result.append(NSAttributedString(string: prefix, attributes: [.font: font, .foregroundColor: gutterColor]))
                if substringRange.length > 0 {
                    result.append(content.attributedSubstring(from: substringRange))
                }
                result.append(NSAttributedString(string: "\n", attributes: [.font: font]))
            }

            return result
        }
    }
}
