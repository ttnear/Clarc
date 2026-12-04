import SwiftUI
import Testing
import ClarcCore
@testable import ClarcChatKit

@MainActor
struct MarkdownResponseTests {
    @Test func fencesPreserveBlankLinesAndShorterFences() {
        let source = "  ````md\r\n\r\n```\r\n\r\n  ````\r\n~~~swift\nlet x = 1"
        #expect(MarkdownContentView.parseBlocks(from: source) == [
            .codeBlock(language: "md", code: "\n```\n"),
            .codeBlock(language: "swift", code: "let x = 1")
        ])
    }

    @Test func escapedPipesAndDataRowsSurvive() {
        let source = "| A | B |\n| :- | -: |\n| a\\|b | `c\\|d` |\n| --- | --- |"
        #expect(MarkdownContentView.parseBlocks(from: source) == [
            .table(headers: ["A", "B"], rows: [["a|b", "`c|d`"], ["---", "---"]], alignments: [.leading, .trailing])
        ])
        #expect(MarkdownContentView.parseBlocks(from: "A | B\n---") == [.text("A | B"), .horizontalRule])
    }

    @Test func linksPreserveVisibleTextAndCode() {
        let value = parseInlineMarkdown("한글 https://example.com, `https://code.example` [문서](https://docs.example)")
        #expect(String(value.characters) == "한글 https://example.com, https://code.example 문서")
        #expect(value.runs.compactMap { $0.link?.host } == ["example.com", "docs.example"])
    }

    @Test func webPreviewUsesLatestLocalURLWithFullQuery() {
        let messages = [
            ChatMessage(role: .assistant, content: "http://localhost:3000/old"),
            ChatMessage(role: .assistant, content: "[New](http://127.0.0.1:8080/new?q=2#result)"),
            ChatMessage(role: .assistant, content: "https://localhost.example.com")
        ]
        #expect(WebPreviewButton.latestURL(in: messages)?.absoluteString == "http://127.0.0.1:8080/new?q=2#result")
        #expect(WebPreviewButton.latestURL(in: [messages[0]])?.host == "localhost")
    }

    @Test func tableWrapsWhenWindowNarrows() throws {
        let source = "| 설정 | 설명 |\n| --- | --- |\n| 모델 | " + String(repeating: "선택한 모델을 사용합니다. ", count: 5) + "|"
        let renderer = ImageRenderer(content: MarkdownContentView(text: source))
        renderer.proposedSize = ProposedViewSize(width: 680, height: nil)
        let wide = try #require(renderer.cgImage)
        renderer.proposedSize = ProposedViewSize(width: 320, height: nil)
        let narrow = try #require(renderer.cgImage)
        #expect(narrow.width <= 321)
        #expect(narrow.height > wide.height)
    }
}

extension MarkdownResponseTests {
    @Test func streamingMarkdownUpdatesAfterFirstLayout() async throws {
        let host = NSHostingView(rootView: StreamingMarkdownView(text: "**첫 줄**").frame(width: 320))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.displayIfNeeded()
        let initialHeight = host.fittingSize.height
        host.rootView = StreamingMarkdownView(text: "## 결과\n\n- 첫 항목\n- 두 번째 항목").frame(width: 320)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while host.fittingSize.height <= initialHeight + 20 && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(host.fittingSize.height > initialHeight + 20)
    }
}
