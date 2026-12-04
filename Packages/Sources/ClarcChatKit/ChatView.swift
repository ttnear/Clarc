import Combine
import SwiftUI
import ClarcCore

public struct ChatView<InputAccessory: View>: View {
    @Environment(WindowState.self) private var windowState
    @Environment(ChatBridge.self) private var chatBridge
    @State private var shortcuts: [ChatShortcut] = []

    private let inputAccessory: InputAccessory

    public init(@ViewBuilder inputAccessory: () -> InputAccessory) {
        self.inputAccessory = inputAccessory()
    }

    public var body: some View {
        VStack(spacing: 0) {
            MessageListView()
                .overlay(alignment: .bottom) {
                    QueuedMessagePreviews()
                        .padding(.horizontal, ClaudeTheme.conversationInset)
                        .padding(.bottom, 4)
                        .frame(maxWidth: ClaudeTheme.conversationWidth, alignment: .trailing)
                }

            InputBarView(accessory: inputAccessory) {
                if windowState.selectedProject != nil && !shortcuts.isEmpty {
                    shortcutBar
                }
            }

            .frame(maxWidth: ClaudeTheme.conversationWidth)

            StatusLineView()
        }
        .background(ClaudeTheme.background)
        .onKeyPress(.escape, phases: .down) { _ in
            if !windowState.messageQueue.isEmpty {
                windowState.messageQueue.removeLast()
                return .handled
            }
            guard chatBridge.isStreaming else { return .ignored }
            Task { await chatBridge.cancelStreaming() }
            return .handled
        }
        .onReceive(NotificationCenter.default.publisher(for: .chatShortcutsDidChange)) { _ in
            shortcuts = ChatShortcutRegistry.currentShortcuts
        }
        .onAppear {
            shortcuts = ChatShortcutRegistry.currentShortcuts
        }
    }

    // MARK: - Shortcut Bar

    private var shortcutBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(shortcuts) { shortcut in
                    Button {
                        executeShortcut(shortcut)
                    } label: {
                        HStack(spacing: 5) {
                            if shortcut.isTerminalCommand {
                                Image(systemName: "terminal").font(.system(size: ClaudeTheme.size(10), weight: .medium))
                            }
                            Text(shortcut.name).font(.system(size: ClaudeTheme.size(12), weight: .medium))
                        }
                        .foregroundStyle(ClaudeTheme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(ClaudeTheme.accentSubtle, in: Capsule())
                        .overlay(Capsule().strokeBorder(ClaudeTheme.accent.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help(shortcut.isTerminalCommand ? "⌨ \(shortcut.message)" : shortcut.message)
                    .disabled(chatBridge.isStreaming)
                }
            }
            .padding(.horizontal, ClaudeTheme.conversationInset)
            .padding(.vertical, 6)
        }
        .background(ClaudeTheme.background)
    }

    private func executeShortcut(_ shortcut: ChatShortcut) {
        guard !chatBridge.isStreaming else { return }
        if shortcut.isTerminalCommand {
            Task { await chatBridge.runTerminalCommand(shortcut.message) }
        } else {
            windowState.inputText = shortcut.message
            Task { await chatBridge.send() }
        }
    }

}

public extension ChatView where InputAccessory == EmptyView {
    init() {
        self.init { EmptyView() }
    }
}

private struct QueuedMessagePreviews: View {
    @Environment(ChatBridge.self) private var chatBridge
    @Environment(WindowState.self) private var windowState

    var body: some View {
        if !windowState.messageQueue.isEmpty {
            ViewThatFits(in: .vertical) {
                entries.fixedSize(horizontal: false, vertical: true)
                ScrollView { entries }
            }
            .frame(maxWidth: 350, maxHeight: 220, alignment: .bottomTrailing)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var entries: some View {
        VStack(alignment: .trailing, spacing: 4) {
            ForEach(windowState.messageQueue) { queued in
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                        .font(.system(size: ClaudeTheme.size(10)))
                        .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.7))

                    Text(queuedDisplayText(queued))
                        .font(.system(size: ClaudeTheme.size(13)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .lineLimit(3)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    let sendLabel = chatBridge.sendingQueuedStopsResponse
                        ? String(localized: "Stop response and send now", bundle: .module)
                        : String(localized: "Send now", bundle: .module)
                    Button {
                        Task { await chatBridge.sendQueuedNowHandler?(queued.id) }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!chatBridge.canSendQueuedNow)
                    .accessibilityLabel(sendLabel)
                    .help(sendLabel)

                    Button {
                        removeQueuedMessage(queued.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: ClaudeTheme.size(9), weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .padding(3)
                            .background(ClaudeTheme.textSecondary.opacity(0.1), in: Circle())
                    }
                    .buttonStyle(.borderless)
                    .help("Remove")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
                .clipShape(Capsule())
                .frame(maxWidth: 350, alignment: .trailing)
                .opacity(0.9)
            }
        }
    }

    private func removeQueuedMessage(_ id: UUID) {
        withAnimation(.easeOut(duration: 0.15)) {
            windowState.dequeueMessage(id: id)
        }
    }

    private func queuedDisplayText(_ queued: QueuedMessage) -> String {
        let parts = queued.attachments.map { $0.path.isEmpty ? $0.name : $0.path }
        if queued.text.isEmpty { return parts.joined(separator: "\n") }
        if parts.isEmpty { return queued.text }
        return ([queued.text] + parts).joined(separator: "\n")
    }
}
