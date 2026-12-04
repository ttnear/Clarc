import AppKit
import SwiftUI
import ClarcCore

extension ChatProvider {
    @MainActor public var image: Image {
        Image(nsImage: self == .openAI ? Self.openAIMark : Self.claudeMark)
            .renderingMode(.template)
    }

    @MainActor private static let openAIMark = loadMark("OpenAIMark")
    @MainActor private static let claudeMark = loadMark("ClaudeMark")

    @MainActor private static func loadMark(_ name: String) -> NSImage {
        guard let url = Bundle.module.url(forResource: name, withExtension: "svg"),
              let image = NSImage(contentsOf: url) else {
            return NSImage(systemSymbolName: "bubble.left", accessibilityDescription: nil) ?? NSImage()
        }
        return image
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
