import Testing
@testable import ClarcCore

@Test func standaloneBrowserCompletion() {
    let directive = #"::browser-complete{title="Checked toolbar"}"#
    #expect(CodexResponsePresentation.isBrowserCompletion(directive + "\n"))
    #expect(CodexResponsePresentation.couldBeBrowserCompletion("::bro"))
    for text in ["```\n" + directive + "\n```", directive + "\nAnswer", "Example " + directive, "::browser-complete{title=invalid}"] {
        #expect(!CodexResponsePresentation.isBrowserCompletion(text))
    }
}

@Test func codexScriptToolClassification() {
    for type in ["mcpToolCall", "dynamicToolCall"] {
        #expect(ToolCall(id: "1", name: "js", input: ["type": .string(type)]).isCodexJavaScriptCall)
    }
    #expect(!ToolCall(id: "1", name: "js").isCodexJavaScriptCall)
}
