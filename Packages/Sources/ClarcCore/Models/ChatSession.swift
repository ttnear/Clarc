import Foundation

public struct ChatSession: Identifiable, Codable, Sendable {
    public static let defaultTitle = "New Session"

    public let id: String
    public let projectId: UUID
    public var title: String
    public var messages: [ChatMessage]
    public let createdAt: Date
    public var updatedAt: Date
    public var isPinned: Bool
    public var isCompleted: Bool
    public var model: String?
    public var effort: String?
    public var permissionMode: PermissionMode?
    public var origin: SessionOrigin
    public var contextPercent: Double?
    public var totalDurationMs: Double?
    public var managedClaudeIDs: [String]?
    public private(set) var historyProviders: [ChatProvider]?

    public init(
        id: String,
        projectId: UUID,
        title: String = ChatSession.defaultTitle,
        messages: [ChatMessage] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        isPinned: Bool = false,
        isCompleted: Bool = false,
        model: String? = nil,
        effort: String? = nil,
        permissionMode: PermissionMode? = nil,
        origin: SessionOrigin = .cliBacked,
        contextPercent: Double? = nil,
        totalDurationMs: Double? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.title = title
        self.messages = messages
        historyProviders = origin == .mixed ? Self.respondingProviders(in: messages) : nil
        let managed = Set(messages.compactMap(\.providerTurn).filter {
            $0.conversation == id && $0.provider == .claude && $0.session != id
        }.compactMap(\.session))
        managedClaudeIDs = managed.isEmpty ? nil : managed.sorted()
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isPinned = isPinned
        self.isCompleted = isCompleted
        self.model = model
        self.effort = effort
        self.permissionMode = permissionMode
        self.origin = origin
        self.contextPercent = contextPercent
        self.totalDurationMs = totalDurationMs
    }

    private static func respondingProviders(in messages: [ChatMessage]) -> [ChatProvider] {
        var used = Set<ChatProvider>()
        var request: ProviderTurn?
        for message in messages {
            if message.role == .user {
                request = message.providerTurn
                if let request, request.through != nil { used.insert(request.provider) }
            } else if request == nil, !message.isError, !message.isCompactBoundary,
                      let provider = message.responseProvider {
                used.insert(provider)
            }
        }
        return [.claude, .openAI].filter(used.contains)
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectId, title, messages, createdAt, updatedAt, isPinned, isCompleted, model, effort, permissionMode, origin, contextPercent, totalDurationMs, managedClaudeIDs, historyProviders
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        projectId = try container.decode(UUID.self, forKey: .projectId)
        title = try container.decode(String.self, forKey: .title)
        messages = try container.decode([ChatMessage].self, forKey: .messages)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isCompleted = try container.decodeIfPresent(Bool.self, forKey: .isCompleted) ?? false
        model = try container.decodeIfPresent(String.self, forKey: .model)
        effort = try container.decodeIfPresent(String.self, forKey: .effort)
        permissionMode = try container.decodeIfPresent(PermissionMode.self, forKey: .permissionMode)
        origin = try container.decodeIfPresent(SessionOrigin.self, forKey: .origin) ?? .legacyClarc
        contextPercent = try container.decodeIfPresent(Double.self, forKey: .contextPercent)
        historyProviders = origin == .mixed ? Self.respondingProviders(in: messages) : nil
        managedClaudeIDs = try container.decodeIfPresent([String].self, forKey: .managedClaudeIDs)
        totalDurationMs = try container.decodeIfPresent(Double.self, forKey: .totalDurationMs)
    }

    public struct Summary: Identifiable, Codable, Sendable, Equatable {
        public let id: String
        public let projectId: UUID
        public var title: String
        public let createdAt: Date
        public var updatedAt: Date
        public var isPinned: Bool
        public var isCompleted: Bool
        public var model: String?
        public var effort: String?
        public var permissionMode: PermissionMode?
        public var origin: SessionOrigin
        public var contextPercent: Double?
        public var totalDurationMs: Double?
        public var managedClaudeIDs: [String]?
        fileprivate var historyProviders: [ChatProvider]?

        public var displayedProviders: [ChatProvider] {
            if let historyProviders, !historyProviders.isEmpty { return historyProviders }
            return [ChatProvider(usesCodex: origin == .codex || (origin == .mixed && model?.hasPrefix("codex:") == true))]
        }

        public init(
            id: String,
            projectId: UUID,
            title: String,
            createdAt: Date,
            updatedAt: Date,
            isPinned: Bool,
            isCompleted: Bool = false,
            model: String? = nil,
            effort: String? = nil,
            permissionMode: PermissionMode? = nil,
            origin: SessionOrigin = .cliBacked,
            contextPercent: Double? = nil,
            totalDurationMs: Double? = nil
        ) {
            self.id = id
            self.projectId = projectId
            self.title = title
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.isPinned = isPinned
            self.isCompleted = isCompleted
            self.model = model
            self.effort = effort
            self.permissionMode = permissionMode
            self.origin = origin
            self.contextPercent = contextPercent
            self.totalDurationMs = totalDurationMs
        }

        private enum CodingKeys: String, CodingKey {
            case id, projectId, title, createdAt, updatedAt, isPinned, isCompleted, model, effort, permissionMode, origin, contextPercent, totalDurationMs, managedClaudeIDs, historyProviders
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            projectId = try container.decode(UUID.self, forKey: .projectId)
            title = try container.decode(String.self, forKey: .title)
            createdAt = try container.decode(Date.self, forKey: .createdAt)
            updatedAt = try container.decode(Date.self, forKey: .updatedAt)
            isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
            isCompleted = try container.decodeIfPresent(Bool.self, forKey: .isCompleted) ?? false
            model = try container.decodeIfPresent(String.self, forKey: .model)
            effort = try container.decodeIfPresent(String.self, forKey: .effort)
            permissionMode = try container.decodeIfPresent(PermissionMode.self, forKey: .permissionMode)
            origin = try container.decodeIfPresent(SessionOrigin.self, forKey: .origin) ?? .legacyClarc
            contextPercent = try container.decodeIfPresent(Double.self, forKey: .contextPercent)
            historyProviders = try container.decodeIfPresent([ChatProvider].self, forKey: .historyProviders)
            if historyProviders == nil, origin == .mixed {
                // Earlier transcripts have per-message attribution but no summary field.
                let transcript = try decoder.container(keyedBy: ChatSession.CodingKeys.self)
                if let messages = try transcript.decodeIfPresent([ChatMessage].self, forKey: .messages) {
                    historyProviders = ChatSession.respondingProviders(in: messages)
                }
            }
            managedClaudeIDs = try container.decodeIfPresent([String].self, forKey: .managedClaudeIDs)
            totalDurationMs = try container.decodeIfPresent(Double.self, forKey: .totalDurationMs)
        }
    }

    public var summary: Summary {
        var value = Summary(
            id: id,
            projectId: projectId,
            title: title,
            createdAt: createdAt,
            updatedAt: updatedAt,
            isPinned: isPinned,
            isCompleted: isCompleted,
            model: model,
            effort: effort,
            permissionMode: permissionMode,
            origin: origin,
            contextPercent: contextPercent,
            totalDurationMs: totalDurationMs
        )
        value.historyProviders = historyProviders
        value.managedClaudeIDs = managedClaudeIDs
        return value
    }
}

extension ChatSession.Summary {
    public func makeSession() -> ChatSession {
        ChatSession(id: id, projectId: projectId, title: title,
                    messages: [], createdAt: createdAt,
                    updatedAt: updatedAt, isPinned: isPinned,
                    isCompleted: isCompleted,
                    model: model, effort: effort, permissionMode: permissionMode,
                    origin: origin,
                    contextPercent: contextPercent, totalDurationMs: totalDurationMs)
    }
}
