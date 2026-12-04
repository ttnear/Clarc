import SwiftUI
import Combine
import ClarcCore

/// Message scroll area — extracted from ChatView to isolate @Observable dependencies on `messages`.
struct MessageListView: View {
    @Environment(ChatBridge.self) private var chatBridge
    @Environment(WindowState.self) private var windowState
    @State private var scrollPosition = ScrollPosition()
    @State private var settledItems: [ChatMessage] = []
    @State private var settledRows: [ResponseRow] = []
    @State private var scrollTask: Task<Void, Never>?
    @State private var isNearBottom = true
    @State private var isOlderCollapsed = true
    @State private var isSessionReady = false

    private let foldThreshold = 30

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                // Fold older messages when count exceeds threshold
                if settledRows.count > foldThreshold {
                    let hiddenCount = settledRows.count - foldThreshold

                    // Expanded state: show older messages
                    if !isOlderCollapsed {
                        messageRows(settledRows.prefix(hiddenCount))
                    }

                    // Fold toggle button
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            isOlderCollapsed.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Group {
                                if isOlderCollapsed {
                                    Text(String(format: String(localized: "Show %lld earlier messages", bundle: .module), hiddenCount))
                                } else {
                                    Text("Collapse earlier messages", bundle: .module)
                                }
                            }
                            .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                            Image(systemName: isOlderCollapsed ? "chevron.down" : "chevron.up")
                                .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                        }
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
                                .fill(ClaudeTheme.surfacePrimary.opacity(0.6))
                        )
                    }
                    .buttonStyle(.plain)

                    messageRows(settledRows.suffix(foldThreshold))
                } else {
                    messageRows(settledRows[...])
                }
            }
            .padding(.horizontal, ClaudeTheme.conversationInset)
            .frame(maxWidth: ClaudeTheme.conversationWidth)
            .frame(maxWidth: .infinity)
            .padding(.top, 16)

            // Streaming view is outside VStack — text deltas don't affect settled layout
            VStack(spacing: 22) {
                if windowState.focusMode {
                    ForEach(chatBridge.pendingQuestions) { tool in
                        AskUserQuestionView(toolCall: tool)
                    }
                } else {
                    StreamingMessageView()
                }

                if chatBridge.isStreaming && chatBridge.pendingQuestions.isEmpty {
                    HStack(alignment: .top, spacing: 0) {
                        StreamingIndicatorView(
                            isThinking: chatBridge.isThinking,
                            startDate: chatBridge.streamingStartDate
                        )
                        Spacer(minLength: 40)
                    }
                }

                if !chatBridge.isStreaming && !settledItems.isEmpty {
                    WebPreviewButton(messages: settledItems)
                        .id("web-preview")
                }
            }
            .padding(.horizontal, ClaudeTheme.conversationInset)
            .frame(maxWidth: ClaudeTheme.conversationWidth)
            .frame(maxWidth: .infinity)
            // Suppress layout animations when switching sessions so the pulse indicator
            // doesn't visually jump as StreamingMessageView changes height.
            .animation(.none, value: windowState.currentSessionId)

            Color.clear.frame(height: 1)
                .padding(.bottom, 16)
        }
        .opacity(isSessionReady && chatBridge.sessionKey == (windowState.currentSessionId ?? windowState.newSessionKey) ? 1 : 0)
        .scrollPosition($scrollPosition)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.top, for: .alignment)
        .onScrollGeometryChange(for: Bool.self) { geo in
            let distanceFromBottom = geo.contentSize.height - geo.visibleRect.maxY
            return distanceFromBottom < 120
        } action: { _, nearBottom in
            isNearBottom = nearBottom
        }
        .task(id: windowState.currentSessionId) {
            isSessionReady = false
            scrollTask?.cancel()
            isOlderCollapsed = true
            scrollPosition = ScrollPosition()
            rebuildSettledItems()
            // Skip scroll/fade delay for empty sessions — appear instantly
            guard !settledItems.isEmpty else {
                isSessionReady = true
                return
            }
            try? await Task.sleep(for: .milliseconds(16))  // 1 frame: scroll after VStack layout is committed
            guard !Task.isCancelled else { return }
            scrollPosition.scrollTo(edge: .bottom)
            // Pre-set isNearBottom so streaming messages that arrive before onScrollGeometryChange
            // fires still trigger scrollToBottomDebounced(), keeping the pulse pinned to the bottom.
            isNearBottom = true
            try? await Task.sleep(for: .milliseconds(32))  // 2 frames: fade-in after scroll settles
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.15)) { isSessionReady = true }
        }
        // The bridge is updated by a deferred observation loop, so at the moment the session id
        // changes (the `.task` above) `chatBridge.messages` can still hold the previous session's
        // messages, or none yet. Rebuild again once the bridge reports the new session / contents.
        .onChange(of: chatBridge.sessionKey) {
            rebuildSettledItems()
            isSessionReady = true
            scrollToBottomDebounced()
        }
        .onChange(of: chatBridge.messages.count) {
            rebuildSettledItems()
            if isNearBottom { scrollToBottomDebounced() }
        }
        .onChange(of: windowState.focusMode) {
            rebuildSettledItems()
            if isNearBottom { scrollToBottomDebounced() }
        }
        .onChange(of: chatBridge.isStreaming) {
            // Starting a resend or completing a response can change rows at the same count.
            rebuildSettledItems()
            if isNearBottom {
                scrollToBottomDebounced()
            }
        }
        .overlay(alignment: .bottom) {
            if !isNearBottom && isSessionReady && !settledItems.isEmpty {
                Button {
                    scrollPosition.scrollTo(edge: .bottom)
                } label: {
                    Image(systemName: "arrow.down")
                        .frame(width: 30, height: 30)
                        .background(ClaudeTheme.inputBackground, in: Circle())
                        .overlay(Circle().strokeBorder(ClaudeTheme.inputBorder))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Scroll to latest message", bundle: .module))
                .help(Text("Scroll to latest message", bundle: .module))
                .padding(.bottom, 6)
            }
        }
        .overlay {
            if settledItems.isEmpty && !chatBridge.isStreaming && windowState.currentSessionId == nil {
                EmptySessionView()
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func messageRows(_ rows: some RandomAccessCollection<ResponseRow>) -> some View {
        ForEach(Array(rows)) { row in
            if row.work.isEmpty {
                MessageBubble(message: row.message)
            } else {
                CompletedResponseView(row: row)
            }
        }
    }

    private func rebuildSettledItems() {
        let messages = chatBridge.messages
        let end = messages.last?.isStreaming == true ? streamingBoundaryIndex(in: messages) : messages.endIndex
        let settled = messages[..<end].filter { !$0.isStreaming }
        let rows = responseRows(groupingThoughtsByTurn(settled))
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            settledItems = settled
            settledRows = windowState.focusMode ? rows.filter {
                let m = $0.message
                return m.role == .user || m.isResponseComplete || m.isError || m.isCompactBoundary
                    || m.blocks.contains { $0.toolCall?.isError == true }
            } : rows
        }
    }

    private func scrollToBottomDebounced() {
        scrollTask?.cancel()
        scrollTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            scrollPosition.scrollTo(edge: .bottom)
        }
    }
}

// MARK: - Message Grouping Helpers

/// Combine reasoning only in the display copy. Original message and tool IDs remain
/// available to persistence, copy, fork and resend operations.
func groupingThoughtsByTurn(_ messages: [ChatMessage]) -> [ChatMessage] {
    var rows: [ChatMessage] = []
    var anchor: (row: Int, block: Int)?
    var excerpts: [String] = []
    var duration: TimeInterval = 0
    var durationsKnown = true
    var hasReadableText = false

    func finishTurn() {
        if let anchor {
            var block = rows[anchor.row].blocks[anchor.block]
            block.thinking = hasReadableText ? excerpts.joined(separator: "\n\n") : nil
            block.isThinkingRedacted = !hasReadableText
            block.thinkingDuration = durationsKnown ? duration : nil
            rows[anchor.row].blocks[anchor.block] = block
        }
        anchor = nil
        excerpts.removeAll(keepingCapacity: true)
        duration = 0
        durationsKnown = true
        hasReadableText = false
    }

    for var message in messages {
        guard message.role == .assistant, !message.isCompactBoundary, !message.isError else {
            finishTurn()
            rows.append(message)
            continue
        }
        guard message.blocks.contains(where: \.isThinking) else {
            rows.append(message)
            continue
        }

        var visible: [MessageBlock] = []
        for block in message.blocks {
            guard block.isThinking else {
                visible.append(block)
                continue
            }
            if block.isThinkingRedacted {
                excerpts.append(String(localized: "Encrypted thought (redacted)", bundle: .module))
            } else if let text = block.thinking?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                excerpts.append(text)
                hasReadableText = true
            } else {
                continue
            }
            if let seconds = block.thinkingDuration { duration += seconds } else { durationsKnown = false }
            if anchor == nil {
                anchor = (rows.count, visible.count)
                visible.append(block)
            }
        }
        message.blocks = visible
        if !visible.isEmpty || !message.attachmentPaths.isEmpty || message.duration != nil {
            rows.append(message)
        }
    }
    finishTurn()
    return rows
}

/// Single-pass partition of messages into (settled, streaming) without scanning the array twice.
fileprivate func partitionByStreaming(_ messages: [ChatMessage]) -> (settled: [ChatMessage], streaming: [ChatMessage]) {
    var settled: [ChatMessage] = []
    var streaming: [ChatMessage] = []
    for m in messages { if m.isStreaming { streaming.append(m) } else { settled.append(m) } }
    return (settled, streaming)
}


fileprivate struct MessageGroup: Identifiable {
    let id: UUID
    let messages: [ChatMessage]
    let isTransientGroup: Bool
}

/// Returns true if the message would render only a transient tool summary (no visible text or non-transient tools).
fileprivate func isPureTransientMessage(_ message: ChatMessage) -> Bool {
    guard message.role == .assistant, !message.isError, !message.isCompactBoundary else { return false }
    // Whitespace-only text is treated as invisible so it doesn't break transient grouping.
    let hasVisibleText = message.blocks.contains {
        guard let text = $0.text else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    if hasVisibleText || message.blocks.contains(where: \.isThinking) || !message.attachmentPaths.isEmpty { return false }
    let toolCalls = message.blocks.compactMap(\.toolCall)
    guard !toolCalls.isEmpty else { return false }
    let hasNonTransient = toolCalls.contains { $0.isError || !ToolCategory(toolName: $0.name).isTransient }
    if hasNonTransient { return false }
    return true
}

/// Returns true if the message has no renderable content — all tool calls were removed
/// (e.g. empty bash output stripped by setToolResult) and there is no text.
/// These messages are invisible in the UI and should not break transient-tool grouping.
fileprivate func isInvisibleMessage(_ message: ChatMessage) -> Bool {
    guard message.role == .assistant, !message.isError, !message.isCompactBoundary, !message.isStreaming else { return false }
    return message.attachmentPaths.isEmpty && message.blocks.allSatisfy { $0.text?.allSatisfy(\.isWhitespace) == true }
}

/// Groups consecutive pure-transient assistant messages into combined groups.
/// - Parameter minGroupSize: Minimum number of transient messages required to collapse into a group.
///   Pass 1 (streaming context) to hide even a single completed tool call the moment the next message starts.
///   Pass 2 (settled list) to keep lone tool calls visible after streaming ends.
fileprivate func groupMessages(_ messages: [ChatMessage], minGroupSize: Int = 2) -> [MessageGroup] {
    var result: [MessageGroup] = []
    var accumulator: [ChatMessage] = []

    func flushAccumulator() {
        guard !accumulator.isEmpty else { return }
        if accumulator.count >= minGroupSize {
            result.append(MessageGroup(id: accumulator[0].id, messages: accumulator, isTransientGroup: true))
        } else {
            for m in accumulator {
                result.append(MessageGroup(id: m.id, messages: [m], isTransientGroup: false))
            }
        }
        accumulator = []
    }

    for message in messages {
        if isPureTransientMessage(message) {
            accumulator.append(message)
        } else if isInvisibleMessage(message) {
            // Skip invisible messages (e.g. all tool calls removed due to empty results).
            // They render nothing in the UI and must not break consecutive transient grouping.
            continue
        } else {
            flushAccumulator()
            result.append(MessageGroup(id: message.id, messages: [message], isTransientGroup: false))
        }
    }
    flushAccumulator()

    return result
}

// MARK: - Shared Helper

/// Returns the start index of the last consecutive non-error assistant sequence.
/// Used to distinguish the settled (previous) / active (streaming) boundary.
private func streamingBoundaryIndex(in messages: [ChatMessage]) -> Int {
    var idx = messages.count - 1
    while idx >= 0 && messages[idx].role == .assistant && !messages[idx].isError {
        idx -= 1
    }
    return idx + 1
}

// MARK: - Streaming Message (isolated view — chatBridge.messages dependency confined to this view)

struct StreamingMessageView: View {
    @Environment(ChatBridge.self) private var chatBridge

    var body: some View {
        let messages = chatBridge.messages
        let activeMessages = groupingThoughtsByTurn(activeResponseMessages(from: messages))
        let (settledActive, streamingActive) = partitionByStreaming(activeMessages)
        Group {
            if !activeMessages.isEmpty {

                if !streamingActive.isEmpty {
                    // Collapse completed transient tool calls (even a single one) the moment
                    // the next streaming message begins, so only the current message stays visible.
                    let groups = groupMessages(settledActive, minGroupSize: 1)
                    ForEach(groups) { group in
                        if group.isTransientGroup {
                            TransientGroupSummaryView(messages: group.messages)
                                .id(group.id)
                        } else if let message = group.messages.first {
                            MessageBubble(message: message)
                                .id(message.id)
                        }
                    }
                } else {
                    // Nothing streaming yet — show each settled message individually.
                    ForEach(settledActive, id: \.id) { message in
                        MessageBubble(message: message)
                            .id(message.id)
                    }
                }

                ForEach(streamingActive, id: \.id) { message in
                    MessageBubble(message: message)
                        .id(message.id)
                }
            }
        }
    }

    /// Returns the last consecutive assistant sequence (including streaming turn) while streaming.
    /// Returns an empty array when not streaming so StreamingMessageView renders nothing.
    private func activeResponseMessages(from messages: [ChatMessage]) -> [ChatMessage] {
        guard messages.last?.isStreaming == true else { return [] }
        return Array(messages[streamingBoundaryIndex(in: messages)...])
    }
}

// MARK: - Transient Group Summary

struct TransientGroupSummaryView: View {
    let messages: [ChatMessage]
    @State private var isExpanded = false

    private var allToolCalls: [ToolCall] {
        messages.flatMap { $0.blocks.compactMap(\.toolCall) }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                        Text(String(format: String(localized: "%lld tools executed", bundle: .module), allToolCalls.count))
                            .font(.system(size: ClaudeTheme.size(12)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: ClaudeTheme.size(9)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isExpanded {
                    ForEach(allToolCalls, id: \.id) { toolCall in
                        ToolResultView(toolCall: toolCall, isMessageStreaming: false)
                    }
                }
            }
            Spacer(minLength: 40)
        }
    }
}

// MARK: - Empty Session

struct EmptySessionView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: ClaudeTheme.size(24), weight: .regular))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .frame(width: 52, height: 52)
                .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 16))

            Text("How can I help you?", bundle: .module)
                .font(.system(size: ClaudeTheme.size(23), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Streaming Indicator

struct StreamingIndicatorView: View {
    let isThinking: Bool
    var startDate: Date?

    var body: some View {
        HStack(spacing: 8) {
            PulseRingView()
                .id("pulse")

            Group {
                if isThinking {
                    Text("Thinking...", bundle: .module)
                } else {
                    Text("Generating response...", bundle: .module)
                }
            }
            .font(.system(size: ClaudeTheme.size(13)))
            .foregroundStyle(ClaudeTheme.textSecondary)

            Spacer()

            if let startDate {
                ElapsedTimeView(startDate: startDate)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium))
    }
}

// MARK: - Elapsed Time

struct ElapsedTimeView: View {
    @Environment(\.locale) private var locale
    let startDate: Date
    @State private var elapsed: TimeInterval = 0
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(elapsed.formattedDuration(locale: locale))
            .font(.system(size: ClaudeTheme.size(12), design: .monospaced))
            .foregroundStyle(ClaudeTheme.textTertiary)
            .onAppear {
                elapsed = Date().timeIntervalSince(startDate)
            }
            .onReceive(timer) { _ in
                elapsed = Date().timeIntervalSince(startDate)
            }
    }
}
