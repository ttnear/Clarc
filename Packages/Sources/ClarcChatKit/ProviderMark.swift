import SwiftUI
import ClarcCore

extension ChatProvider {
    public var image: Image {
        Image(self == .openAI ? "OpenAIMark" : "ClaudeMark", bundle: .module)
    }
}

public struct ProviderMark: View {
    let provider: ChatProvider
    let size: CGFloat

    public init(_ provider: ChatProvider, size: CGFloat = 14) {
        self.provider = provider
        self.size = size
    }

    public var body: some View {
        provider.image
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(provider == .claude ? Color(light: .hex(0xAF5036), dark: .hex(0xEB9B7E)) : ClaudeTheme.textPrimary)
            .accessibilityLabel(Text(verbatim: provider.name))
            .help(provider.name)
    }
}
