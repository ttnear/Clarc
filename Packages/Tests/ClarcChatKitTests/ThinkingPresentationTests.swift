import ClarcCore
import Testing
@testable import ClarcChatKit

@MainActor
struct ThinkingPresentationTests {
    @Test(arguments: [false, true])
    func groupsWithinTurnsWhileKeepingInterleavedContent(streaming: Bool) {
        let tool = MessageBlock.toolCall(ToolCall(id: "image", name: "imageView"))
        let messages = [
            ChatMessage(role: .assistant, blocks: [.thinking("First", duration: 1), tool, .thinking("Second", duration: 2)]),
            ChatMessage(role: .assistant, blocks: [.thinking("Third", duration: 3)], isStreaming: streaming),
            ChatMessage(role: .assistant, content: "Response"),
            ChatMessage(role: .user, content: "Next"),
            ChatMessage(role: .assistant, blocks: [.thinking("Separate")], isStreaming: streaming)
        ]
        let rows = groupingThoughtsByTurn(messages)
        #expect(rows.map(\.id) == [messages[0].id, messages[2].id, messages[3].id, messages[4].id])
        #expect(rows[0].blocks[0].thinking == "First\n\nSecond\n\nThird")
        #expect(rows[0].blocks[0].thinkingDuration == 6)
        #expect(rows[0].blocks[1] == tool)
        #expect(rows.last?.blocks.first?.thinking == "Separate")
        #expect(messages[0].blocks.count == 3)
    }

    @Test func hidesEmptyThoughtsAndPreservesRedaction() {
        let rows = groupingThoughtsByTurn([
            ChatMessage(role: .assistant, blocks: [.thinking(" \n")]),
            ChatMessage(role: .assistant, blocks: [.redactedThinking(), .redactedThinking()])
        ])
        #expect(rows.count == 1)
        #expect(rows.first?.blocks.count == 1)
        #expect(rows.first?.blocks.first?.isThinkingRedacted == true)
        #expect(rows.first?.blocks.first?.thinking == nil)
    }
}
