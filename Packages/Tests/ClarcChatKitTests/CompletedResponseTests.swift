import AppKit
import ClarcCore
import SwiftUI
import Testing
@testable import ClarcChatKit

@MainActor
struct CompletedResponseTests {
    private let read = MessageBlock.toolCall(ToolCall(id: "read", name: "Read", result: "file"))
    private let failed = MessageBlock.toolCall(ToolCall(id: "failed", name: "Bash", result: "failed", isError: true))

    @Test func separatesWorkAndPreservesAnswerAndErrors() throws {
        let first = ChatMessage(role: .assistant, blocks: [.text("진행 설명"), read, failed])
        let answer = ChatMessage(role: .assistant, blocks: [.text("결과"), .text("검증")], isResponseComplete: true, duration: 278)
        let rows = responseRows([first, answer])
        #expect(rows.map(\.id) == [first.id, answer.id])
        #expect(rows.first?.message.blocks == [failed])
        #expect(rows.last?.message.blocks == answer.blocks)
        #expect(rows.last?.work == Array(first.blocks.prefix(2)))
        #expect(rows.last?.duration == 278)
    }

    @Test func preservesInterruptedAndSimpleTurns() {
        let interrupted = ChatMessage(role: .assistant, blocks: [read], duration: 2)
        let question = ChatMessage(role: .user, content: "다음 질문")
        let simple = ChatMessage(role: .assistant, content: "답변", isResponseComplete: true)
        let rows = responseRows([interrupted, question, simple])
        #expect(rows.allSatisfy { $0.work.isEmpty })
        #expect(rows.map(\.message) == [interrupted, question, simple])
    }

    @Test func rendersFoldedAndExpandedAtNarrowWidth() throws {
        let message = ChatMessage(role: .assistant, blocks: [.text("질문 카드의 표시 조건을 확인했습니다."), read,
            .text("**질문 카드**를 집중 모드에서도 볼 수 있습니다.")], isResponseComplete: true, duration: 278)
        let row = try #require(responseRows([message]).first)
        func render(expanded: Bool) throws -> CGImage {
            let content = CompletedResponseView(row: row, expanded: expanded)
                .environment(ChatBridge()).environment(WindowState())
                .environment(\.locale, Locale(identifier: "ko"))
                .padding(12).frame(width: 380).background(Color(nsColor: .windowBackgroundColor))
            let image = try #require(ImageRenderer(content: content).cgImage)
            if let directory = ProcessInfo.processInfo.environment["CLARC_WORK_SNAPSHOTS"] {
                let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                try data?.write(to: URL(fileURLWithPath: directory).appendingPathComponent(expanded ? "expanded.png" : "collapsed.png"))
            }
            return image
        }
        let folded = try render(expanded: false)
        let expanded = try render(expanded: true)
        #expect(folded.width == 380 && expanded.width == 380)
        #expect(expanded.height > folded.height)
    }
}
