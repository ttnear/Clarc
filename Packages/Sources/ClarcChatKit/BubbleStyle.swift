import SwiftUI
import ClarcCore

// MARK: - Bubble Variant

enum BubbleVariant {
    case user
    case error
    case tool
    case toolError
}

// MARK: - Bubble Style Modifier

struct BubbleStyle: ViewModifier {
    let variant: BubbleVariant

    // MARK: - Shared Constants

    static let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    static let contentPadding = EdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14)
    static let userShape = RoundedRectangle(cornerRadius: 22, style: .continuous)
    static let toolPadding = EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
    static let borderWidth: CGFloat = 0.5

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(background, in: shape)
            .overlay(border)
    }

    // MARK: - Variant Properties

    private var padding: EdgeInsets {
        switch variant {
        case .user:
            return EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
        case .tool, .toolError:
            return Self.toolPadding
        default:
            return Self.contentPadding
        }
    }

    private var background: some ShapeStyle {
        switch variant {
        case .user:       AnyShapeStyle(ClaudeTheme.userBubble)
        case .error:      AnyShapeStyle(ClaudeTheme.statusError.opacity(0.08))
        case .tool:       AnyShapeStyle(ClaudeTheme.surfacePrimary)
        case .toolError:  AnyShapeStyle(ClaudeTheme.statusError.opacity(0.06))
        }
    }

    @ViewBuilder
    private var border: some View {
        switch variant {
        case .user:
            EmptyView()
        case .error:
            shape.strokeBorder(ClaudeTheme.statusError.opacity(0.3), lineWidth: Self.borderWidth)
        case .toolError:
            shape.strokeBorder(ClaudeTheme.statusError.opacity(0.3), lineWidth: Self.borderWidth)
        default:
            shape.strokeBorder(ClaudeTheme.border, lineWidth: Self.borderWidth)
        }
    }

    private var shape: RoundedRectangle {
        variant == .user ? Self.userShape : Self.cardShape
    }
}

// MARK: - View Extension

extension View {
    func bubbleStyle(_ variant: BubbleVariant) -> some View {
        modifier(BubbleStyle(variant: variant))
    }
}
