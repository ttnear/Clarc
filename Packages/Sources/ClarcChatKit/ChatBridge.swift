import Foundation
import ClarcCore

/// Per-window observable bridge between chat views (ClarcChatKit) and the app-layer services.
///
/// The app target creates one `ChatBridge` per window, sets up action handlers, and keeps the
/// streaming state properties updated. Chat views consume this object via the SwiftUI environment.
@Observable
@MainActor
public final class ChatBridge {

    // MARK: - Streaming State (pushed by AppState)

    public var messages: [ChatMessage] = []
    /// Key of the session `messages` belongs to, set together with `messages` so views can tell when
    /// the bridge has caught up with a session switch (it lags the window's `currentSessionId`).
    public var sessionKey: String = ""
    public var pendingQuestions: [ToolCall] = []
    public var isStreaming: Bool = false
    public var isThinking: Bool = false
    public var streamingStartDate: Date?
    public var lastTurnContextUsedPercentage: Double?
    public var usesCodex = false
    public var modelDisplayName: String = ""
    public var sessionStats: ChatSessionStats = ChatSessionStats()
    public var autoPreviewSettings: AttachmentAutoPreviewSettings = AttachmentAutoPreviewSettings()

    // MARK: - Action Handlers (set up by the app target)

    public var sendingQueuedStopsResponse = false
    public var canSendQueuedNow = false
    public var sendQueuedNowHandler: ((UUID) async -> Void)?
    public var sendHandler: ((QueuedMessage?) async -> Void)?
    public var cancelStreamingHandler: (() async -> Void)?
    public var sendSlashCommandHandler: ((String) async -> Void)?
    public var runTerminalCommandHandler: ((String) async -> Void)?
    public var editAndResendHandler: ((UUID, String) async -> Void)?
    public var forkFromHereHandler: ((UUID) async -> Void)?
    public var fetchRateLimitHandler: (() async -> RateLimitUsage?)?

    // MARK: - Init

    public init() {}

    // MARK: - Action Methods

    public func send(_ queued: QueuedMessage? = nil) async {
        await sendHandler?(queued)
    }

    public func cancelStreaming() async {
        await cancelStreamingHandler?()
    }

    public func sendSlashCommand(_ command: String) async {
        await sendSlashCommandHandler?(command)
    }

    public func runTerminalCommand(_ command: String) async {
        await runTerminalCommandHandler?(command)
    }

    public func editAndResend(messageId: UUID, newContent: String) async {
        await editAndResendHandler?(messageId, newContent)
    }

    public func forkFromHere(messageId: UUID) async {
        await forkFromHereHandler?(messageId)
    }

    public func fetchRateLimit() async -> RateLimitUsage? {
        await fetchRateLimitHandler?()
    }
}
