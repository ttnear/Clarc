import ClarcCore
import SwiftUI

struct ResponseRow: Identifiable {
    var message: ChatMessage
    var work: [MessageBlock] = []
    var duration: TimeInterval?
    var id: UUID { message.id }
}

extension ToolCall {
    var isCommandFailure: Bool {
        isError && ToolCategory(toolName: name) == .execution
    }
}

/// Providers can emit several assistant messages per turn, or several text items
/// inside one message. Preserve the trailing answer text together.
func responseRows(_ messages: [ChatMessage], focusMode: Bool = false) -> [ResponseRow] {
    var rows: [ResponseRow] = []
    var turn: [ChatMessage] = []

    func isVisibleInFocus(_ message: ChatMessage) -> Bool {
        message.isResponseComplete || message.blocks.contains {
            guard let tool = $0.toolCall else { return false }
            return tool.isError || tool.name == "AskUserQuestion"
        }
    }

    func finish() {
        defer { turn.removeAll(keepingCapacity: true) }
        guard let last = turn.last, last.isResponseComplete,
              let answerRow = turn.lastIndex(where: { !$0.content.allSatisfy(\.isWhitespace) }),
              let lastText = turn[answerRow].blocks.lastIndex(where: { $0.text?.allSatisfy(\.isWhitespace) == false })
        else {
            guard focusMode else {
                rows += turn.map { ResponseRow(message: $0) }
                return
            }
            var work: [MessageBlock] = []
            var visible = turn.compactMap { original -> ResponseRow? in
                var message = original
                message.blocks = original.blocks.filter { block in
                    guard block.toolCall?.isCommandFailure == true else { return true }
                    work.append(block)
                    return false
                }
                return isVisibleInFocus(message) ? ResponseRow(message: message) : nil
            }
            if !work.isEmpty, var message = turn.last {
                if visible.isEmpty {
                    message.blocks = []
                    message.attachmentPaths = []
                    message.duration = nil
                    visible.append(ResponseRow(message: message))
                }
                visible[visible.count - 1].work = work
            }
            rows += visible
            return
        }

        let lastAction = turn[answerRow].blocks[..<lastText].lastIndex { $0.isToolCall || $0.isThinking }
        let answerStart = lastAction.map { $0 + 1 } ?? 0
        var work: [MessageBlock] = []
        var visible: [ChatMessage] = []
        for (index, original) in turn.enumerated() {
            var message = original
            message.blocks = original.blocks.enumerated().compactMap { offset, block in
                if index == answerRow && offset >= answerStart && block.isText { return block }
                if let tool = block.toolCall,
                   (tool.isError && !(focusMode && tool.isCommandFailure))
                    || ["askuserquestion", "imagegeneration"].contains(tool.name.lowercased()) {
                    return block
                }
                if block.isThinking || block.isToolCall || block.text?.allSatisfy(\.isWhitespace) == false {
                    work.append(block)
                }
                return nil
            }
            if !message.blocks.isEmpty || !message.attachmentPaths.isEmpty { visible.append(message) }
        }
        guard !work.isEmpty else {
            rows += turn.filter { !$0.blocks.isEmpty || !$0.attachmentPaths.isEmpty || $0.duration != nil }
                .filter { !focusMode || isVisibleInFocus($0) }
                .map { ResponseRow(message: $0) }
            return
        }
        for var message in visible {
            message.duration = nil
            if message.id == turn[answerRow].id { message.isResponseComplete = true }
            if focusMode && !isVisibleInFocus(message) { continue }
            rows.append(ResponseRow(message: message, work: message.id == turn[answerRow].id ? work : [], duration: last.duration))
        }
    }

    for message in messages {
        if message.role != .assistant || message.isError || message.isCompactBoundary {
            finish()
            rows.append(ResponseRow(message: message))
        } else {
            if let previous = turn.last,
               previous.duration != nil || previous.codexTurnID != message.codexTurnID {
                finish()
            }
            turn.append(message)
        }
    }
    finish()
    return rows
}

struct CompletedResponseView: View {
    @Environment(\.locale) private var locale
    let row: ResponseRow
    @State private var expanded = false

    init(row: ResponseRow, expanded: Bool = false) {
        self.row = row
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(WorkEntry.entries(row.work)) { entry in
                        if let category = entry.category {
                            DisclosureGroup {
                                ForEach(entry.blocks) { block in
                                    if let tool = block.toolCall {
                                        ToolResultView(toolCall: tool, compactWorkDetail: true)
                                    }
                                }
                            } label: {
                                Label {
                                    if category == .readOnly {
                                        Text("File operations (\(entry.blocks.count))", bundle: .module)
                                    } else {
                                        Text("Commands (\(entry.blocks.count))", bundle: .module)
                                    }
                                } icon: {
                                    Image(systemName: category.sfSymbol)
                                }
                                .font(.system(size: ClaudeTheme.messageSize(12)))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                            }
                        } else if let text = entry.block.text {
                            MarkdownContentView(text: text)
                        } else if let tool = entry.block.toolCall {
                            ToolResultView(toolCall: tool, compactWorkDetail: true)
                        } else if entry.block.isThinking {
                            ThinkingBlockView(block: entry.block, isMessageStreaming: false)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
            } label: {
                Group {
                    if let duration = row.duration {
                        Text("Worked for \(duration.formattedDuration(locale: locale))", bundle: .module)
                    } else {
                        Text("Work details", bundle: .module)
                    }
                }
                .font(.system(size: ClaudeTheme.messageSize(13)))
                .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .disclosureGroupStyle(WorkDisclosureStyle())
            MessageBubble(message: row.message)
        }
    }
}

private struct WorkDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    configuration.label
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if configuration.isExpanded { configuration.content }
        }
    }
}

private struct WorkEntry: Identifiable {
    var blocks: [MessageBlock]
    var block: MessageBlock { blocks[0] }
    let category: ToolCategory?
    var id: String { block.id }

    static func entries(_ blocks: [MessageBlock]) -> [Self] {
        var entries: [Self] = []
        for block in blocks {
            let category = block.toolCall.flatMap { tool -> ToolCategory? in
                let category = ToolCategory(toolName: tool.name)
                return category.isTransient && tool.result != nil ? category : nil
            }
            if let category, entries.last?.category == category {
                entries[entries.count - 1].blocks.append(block)
            } else {
                entries.append(Self(blocks: [block], category: category))
            }
        }
        return entries
    }
}
