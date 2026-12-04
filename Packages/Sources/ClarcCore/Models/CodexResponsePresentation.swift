import Foundation

public enum CodexResponsePresentation {
    private static let prefix = "::browser-complete{title="

    /// Only a standalone directive has UI semantics. Quoted examples and code fences are prose.
    public static func isBrowserCompletion(_ text: String) -> Bool {
        guard text.hasPrefix(prefix) else { return false }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.last == "}", !line.contains(where: \.isNewline) else { return false }
        let title = line.dropFirst(prefix.count).dropLast()
        return (try? JSONDecoder().decode(String.self, from: Data(title.utf8))) != nil
    }

    public static func couldBeBrowserCompletion(_ text: String) -> Bool {
        prefix.hasPrefix(text) || (text.hasPrefix(prefix) && !text.contains(where: \.isNewline))
    }
}

extension ToolCall {
    public var isCodexJavaScriptCall: Bool {
        guard name == "js" else { return false }
        return input["type"]?.stringValue == "mcpToolCall" || input["type"]?.stringValue == "dynamicToolCall"
    }
}
