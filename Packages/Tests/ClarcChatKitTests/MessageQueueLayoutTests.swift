import AppKit
import ClarcCore
import SwiftUI
import Testing
@testable import ClarcChatKit

@MainActor
struct MessageQueueLayoutTests {
    @Test func queueKeepsTheConversationViewportInPlace() throws {
        func viewport(queueCount: Int) throws -> CGRect {
            let state = WindowState()
            for index in 0..<queueCount {
                state.enqueueMessage(text: "Queued message \(index)\nSecond line", attachments: [])
            }
            let host = NSHostingView(rootView: ChatView()
                .environment(state)
                .environment(ChatBridge())
                .frame(width: 600, height: 550))
            host.frame.size = CGSize(width: 600, height: 550)
            host.layoutSubtreeIfNeeded()

            func scrollFrames(in view: NSView) -> [CGRect] {
                let frames = view.subviews.flatMap { scrollFrames(in: $0) }
                guard view is NSScrollView else { return frames }
                return frames + [view.convert(view.bounds, to: host)]
            }

            return try #require(scrollFrames(in: host).max { $0.height < $1.height })
        }

        let empty = try viewport(queueCount: 0)
        #expect(empty.height > 250)
        for count in [1, 3, 12] {
            #expect(try viewport(queueCount: count) == empty)
        }
    }
}
