public enum ChatProvider: String, Codable, Sendable {
    case claude, openAI

    public init(usesCodex: Bool) {
        self = usesCodex ? .openAI : .claude
    }

    public var name: String { self == .openAI ? "OpenAI" : "Claude" }
}
