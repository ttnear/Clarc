import Foundation

public struct InteractiveTerminalState: Identifiable, Sendable {
    public static let toolName = "interactive_terminal"

    public let id = UUID()
    public let title: String
    public let provider: ChatProvider?
    public let executable: String
    public let arguments: [String]
    public var environment: [String]?
    public var currentDirectory: String?
    public var initialCommand: String?
    public var reportToChat: Bool
    public var projectID: UUID?
    public var sessionID: String?

    public init(
        title: String,
        provider: ChatProvider? = nil,
        executable: String,
        arguments: [String],
        environment: [String]? = nil,
        currentDirectory: String? = nil,
        initialCommand: String? = nil,
        reportToChat: Bool = true,
        projectID: UUID? = nil,
        sessionID: String? = nil
    ) {
        self.title = title
        self.provider = provider
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.initialCommand = initialCommand
        self.projectID = projectID
        self.sessionID = sessionID
        self.reportToChat = reportToChat
    }
}
