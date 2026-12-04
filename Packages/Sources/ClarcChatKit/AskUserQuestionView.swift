import SwiftUI
import ClarcCore

/// Interactive UI for a Claude Code `AskUserQuestion` tool call.
struct AskUserQuestionView: View {
    let toolCall: ToolCall
    @Environment(WindowState.self) private var windowState

    @Environment(ChatBridge.self) private var bridge
    @State private var selections: [String: Set<String>] = [:]
    @State private var submitting = false
    @State private var submissionFailed = false

    var body: some View {
        if let form = AskUserQuestion(input: toolCall.input), !toolCall.isError {
            let pending = bridge.pendingQuestions.contains { $0.id == toolCall.id }
            let immediate = form.questions.count == 1 && !form.questions[0].multiSelect
            VStack(alignment: .leading, spacing: 12) {
                ForEach(form.questions) { question in
                    Label {
                        if let header = question.header { Text(verbatim: header) }
                        else { Text("Question", bundle: .module) }
                    } icon: { Image(systemName: "questionmark.circle") }
                    .font(.system(size: ClaudeTheme.messageSize(13), weight: .semibold))
                    MarkdownContentView(text: question.question)
                        .fixedSize(horizontal: false, vertical: true)
                    if pending && toolCall.result == nil {
                        ForEach(question.options) { option in
                            let selected = selections[question.id, default: []].contains(option.label)
                            Button {
                                submissionFailed = false
                                if immediate {
                                    submit([question.question: option.label])
                                } else if question.multiSelect && selected {
                                    selections[question.id]?.remove(option.label)
                                } else if question.multiSelect {
                                    selections[question.id, default: []].insert(option.label)
                                } else {
                                    selections[question.id] = [option.label]
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if !immediate {
                                        Image(systemName: question.multiSelect
                                            ? (selected ? "checkmark.square.fill" : "square")
                                            : (selected ? "largecircle.fill.circle" : "circle"))
                                            .padding(.leading, 10)
                                    }
                                    optionLabel(option)
                                }
                                .background(selected ? ClaudeTheme.accentSubtle : ClaudeTheme.surfaceSecondary,
                                            in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
                if let answer = toolCall.result {
                    Label {
                        Text(verbatim: answer)
                            .textSelection(.enabled)
                    } icon: { Image(systemName: "checkmark.circle.fill") }
                } else if !pending {
                    Text("Interrupted", bundle: .module)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                } else if !immediate {
                    let answers = form.questions.reduce(into: [String: String]()) { values, question in
                        let labels = question.options.map(\.label).filter { selections[question.id]?.contains($0) == true }
                        if !labels.isEmpty { values[question.question] = labels.joined(separator: ", ") }
                    }
                    Button { submit(answers) } label: { Text("Submit", bundle: .module) }
                        .disabled(!form.questions.allSatisfy { answers[$0.question] != nil })
                }
                if submissionFailed && pending {
                    Text("Answer could not be sent. Try again.", bundle: .module)
                        .foregroundStyle(ClaudeTheme.statusError)
                }
            }
            .disabled(submitting)
            .bubbleStyle(.tool)
        } else {
            ToolResultView(toolCall: toolCall)
        }
    }

    private func submit(_ answers: [String: String]) {
        guard !submitting else { return }
        submitting = true
        Task {
            submissionFailed = await windowState.answerQuestionHandler?(toolCall.id, answers) != true
            submitting = false
        }
    }

    @ViewBuilder
    private func optionLabel(_ option: AskUserQuestion.Option) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            InlineMarkdownText(parseInlineMarkdown(option.label, size: 13, weight: .medium))
                .font(.system(size: ClaudeTheme.messageSize(13), weight: .medium))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let desc = option.description, !desc.isEmpty {
                InlineMarkdownText(parseInlineMarkdown(desc, size: 12))
                    .font(.system(size: ClaudeTheme.messageSize(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
