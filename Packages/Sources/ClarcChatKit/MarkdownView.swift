import Combine
import SwiftUI
import ClarcCore

// MARK: - Render Group Cache

/// Shared cache that retains markdown parse results regardless of view recreation (.id changes).
/// NSCache is automatically purged under memory pressure.
private final class RenderGroupCache: @unchecked Sendable {
    static let shared = RenderGroupCache()
    private let cache = NSCache<NSString, CacheEntry>()

    private final class CacheEntry {
        let groups: [RenderGroup]
        init(_ groups: [RenderGroup]) { self.groups = groups }
    }

    init() {
        cache.countLimit = 200
        NotificationCenter.default.addObserver(forName: .clarcThemeDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.cache.removeAllObjects()
        }
    }

    func get(_ key: String) -> [RenderGroup]? {
        cache.object(forKey: key as NSString)?.groups
    }

    func set(_ key: String, _ groups: [RenderGroup]) {
        cache.setObject(CacheEntry(groups), forKey: key as NSString)
    }
}

// Parse partial responses at a bounded rate and keep them out of the history cache.
struct StreamingMarkdownView: View {
    let text: String
    @State private var rendered: MarkdownContentView?
    private static let timer = Timer.publish(every: 0.15, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            if let rendered { rendered } else { Text(verbatim: text) }
        }
        .onAppear { refresh() }
        .onReceive(Self.timer) { _ in refresh() }
    }

    private func refresh() {
        if rendered?.text != text { rendered = MarkdownContentView(text: text, cacheResult: false) }
    }
}

// MARK: - Markdown Content View

/// Renders markdown text with styled code blocks, headers, lists, and rich text.
public struct MarkdownContentView: View {
    let text: String
    private let cachedGroups: [RenderGroup]

    public init(text: String) { self.init(text: text, cacheResult: true) }

    init(text: String, cacheResult: Bool) {
        self.text = text
        guard cacheResult else {
            cachedGroups = Self.buildRenderGroups(for: text)
            return
        }
        let groups: [RenderGroup]
        let cacheKey = "\(ClaudeTheme.messageSize(15)):\(text)"
        if let cached = RenderGroupCache.shared.get(cacheKey) {
            groups = cached
        } else {
            groups = Self.buildRenderGroups(for: text)
            RenderGroupCache.shared.set(cacheKey, groups)
        }
        cachedGroups = groups
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(cachedGroups.enumerated()), id: \.offset) { _, group in
                switch group {
                case .attributedText(let attrStr):
                    InlineMarkdownText(attrStr)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        // Reserve the text's ideal height so the final line can't be
                        // clipped at the bubble edge (markdown strips trailing newlines).
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .listItem(let indent, let marker, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(verbatim: marker)
                            .font(.system(size: ClaudeTheme.messageSize(14)).monospacedDigit())
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .frame(minWidth: 16, alignment: .trailing)
                        InlineMarkdownText(text)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(min(indent, 12)) * 5)
                    .textSelection(.enabled)
                case .blockquote(let attrStr):
                    BlockquoteView(content: attrStr)
                case .codeBlock(let language, let code):
                    CodeBlockView(language: language, code: code)
                        .padding(.vertical, 3)
                case .table(let headers, let rows, let alignments):
                    MarkdownTableView(headers: headers, rows: rows, alignments: alignments)
                        .padding(.vertical, 3)
                case .horizontalRule:
                    ClaudeThemeDivider()
                        .padding(.vertical, 8)
                }
            }
        }

    }

    // MARK: - Render Groups

    private static func buildRenderGroups(for text: String) -> [RenderGroup] {
        let blocks = parseBlocks(from: text)
        var groups: [RenderGroup] = []
        var current = AttributedString()
        var hasContent = false
        var afterSpacer = false

        // Buffer for consecutive blockquote lines; rendered as a single group with a continuous left bar
        var quoteBuffer = AttributedString()
        var quoteHasContent = false

        func flushQuote() {
            guard quoteHasContent else { return }
            var trimmed = quoteBuffer
            while trimmed.characters.last == "\n" {
                let lastIdx = trimmed.characters.index(before: trimmed.endIndex)
                trimmed.removeSubrange(lastIdx..<trimmed.endIndex)
            }
            if !trimmed.characters.isEmpty {
                groups.append(.blockquote(trimmed))
            }
            quoteBuffer = AttributedString()
            quoteHasContent = false
        }

        func flush() {
            flushQuote()
            guard hasContent else {
                afterSpacer = false
                return
            }
            // Remove trailing unnecessary newlines
            var trimmed = current
            while trimmed.characters.last == "\n" {
                let lastIdx = trimmed.characters.index(before: trimmed.endIndex)
                trimmed.removeSubrange(lastIdx..<trimmed.endIndex)
            }
            if !trimmed.characters.isEmpty {
                groups.append(.attributedText(trimmed))
            }
            current = AttributedString()
            hasContent = false
            afterSpacer = false
        }

        for block in blocks {
            // Any non-blockquote block ends an in-progress quote group
            if case .blockquote = block {} else if case .spacer = block {} else {
                flushQuote()
            }

            switch block {
            case .codeBlock(let lang, let code):
                flush()
                groups.append(.codeBlock(language: lang, code: code))

            case .table(let headers, let rows, let alignments):
                flush()
                groups.append(.table(headers: headers, rows: rows, alignments: alignments))

            case .horizontalRule:
                flush()
                groups.append(.horizontalRule)

            case .heading(let level, let content):
                flush()
                let size: CGFloat = [21, 18, 16, 15, 15, 15][level - 1]
                groups.append(.attributedText(parseInlineMarkdown(content, size: size, weight: .semibold)))

            case .text(let content):
                if hasContent { current.append(AttributedString(afterSpacer ? "\n\n" : "\n")) }
                afterSpacer = false
                current.append(inlineMarkdown(content))
                hasContent = true

            case .unorderedListItem(let indent, let content):
                flush()
                let checked = content.lowercased().hasPrefix("[x] ")
                let task = checked || content.hasPrefix("[ ] ")
                let marker = task ? (checked ? "☑" : "☐") : "•"
                groups.append(.listItem(indent: indent.count, marker: marker,
                                        text: inlineMarkdown(task ? String(content.dropFirst(4)) : content)))

            case .orderedListItem(let indent, let number, let content):
                flush()
                groups.append(.listItem(indent: indent.count, marker: "\(number).", text: inlineMarkdown(content)))

            case .blockquote(let content):
                if quoteHasContent {
                    quoteBuffer.append(AttributedString("\n"))
                } else {
                    flush()
                }
                var itemText = inlineMarkdown(content)
                itemText.foregroundColor = ClaudeTheme.textSecondary
                quoteBuffer.append(itemText)
                quoteHasContent = true

            case .spacer:
                if quoteHasContent {
                    // Empty line inside a quote run: keep it as a paragraph break within the same quote group
                    quoteBuffer.append(AttributedString("\n"))
                } else {
                    // Just set a flag instead of flushing → handled as \n\n in the next block
                    afterSpacer = hasContent
                }
            }
        }

        flush()
        return groups
    }

    // MARK: - Inline Markdown

    private static func inlineMarkdown(_ content: String) -> AttributedString {
        parseInlineMarkdown(content)
    }

    // MARK: - Block Parsing

    static func parseBlocks(from text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var currentText = ""
        var openFence: (marker: Character, length: Int)?
        var codeLanguage = ""
        var codeLines: [String] = []
        var index = 0

        func flushText() {
            let trimmed = currentText.trimmingTrailingNewlines()
            if !trimmed.isEmpty {
                blocks.append(.text(trimmed))
            }
            currentText = ""
        }

        while index < lines.count {
            let line = lines[index]

            let indent = line.prefix { $0 == " " }.count
            let candidate = line.dropFirst(indent)
            if let fence = openFence {
                let run = candidate.prefix { $0 == fence.marker }
                if indent <= 3, run.count >= fence.length, candidate.dropFirst(run.count).allSatisfy(\.isWhitespace) {
                    blocks.append(.codeBlock(language: codeLanguage, code: codeLines.joined(separator: "\n")))
                    openFence = nil
                    codeLines.removeAll(keepingCapacity: true)
                } else {
                    codeLines.append(line)
                }
                index += 1
                continue
            }
            if indent <= 3, let marker = candidate.first, marker == "`" || marker == "~" {
                let length = candidate.prefix { $0 == marker }.count
                let info = candidate.dropFirst(length)
                if length >= 3, marker == "~" || !info.contains("`") {
                    flushText()
                    openFence = (marker, length)
                    codeLanguage = String(info.split(whereSeparator: \.isWhitespace).first ?? "")
                    index += 1
                    continue
                }
            }

            // Table detection: check if current line + next two lines form a table
            if let table = parseTable(lines: lines, startIndex: index) {
                flushText()
                blocks.append(.table(headers: table.headers, rows: table.rows, alignments: table.alignments))
                index = table.endIndex
                continue
            }

            // Heading
            if let headingMatch = parseHeading(line) {
                flushText()
                blocks.append(.heading(level: headingMatch.level, content: headingMatch.content))
                index += 1
                continue
            }

            // Horizontal rule
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.count >= 3,
               (trimmedLine.allSatisfy({ $0 == "-" || $0 == " " }) && trimmedLine.contains("-")) ||
               (trimmedLine.allSatisfy({ $0 == "*" || $0 == " " }) && trimmedLine.contains("*")) ||
               (trimmedLine.allSatisfy({ $0 == "_" || $0 == " " }) && trimmedLine.contains("_")),
               trimmedLine.filter({ $0 != " " }).count >= 3 {
                flushText()
                blocks.append(.horizontalRule)
                index += 1
                continue
            }

            // Unordered list item
            if let listContent = parseUnorderedListItem(line) {
                flushText()
                blocks.append(.unorderedListItem(indent: String(line.prefix(while: \.isWhitespace)), content: listContent))
                index += 1
                continue
            }

            // Ordered list item
            if let (number, listContent) = parseOrderedListItem(line) {
                flushText()
                blocks.append(.orderedListItem(indent: String(line.prefix(while: \.isWhitespace)), number: number, content: listContent))
                index += 1
                continue
            }

            // Blockquote
            if trimmedLine.hasPrefix(">") {
                flushText()
                var quoteContent = String(trimmedLine.dropFirst())
                if quoteContent.hasPrefix(" ") {
                    quoteContent = String(quoteContent.dropFirst())
                }
                blocks.append(.blockquote(content: quoteContent))
                index += 1
                continue
            }

            // Empty line
            if trimmedLine.isEmpty {
                if !currentText.isEmpty {
                    flushText()
                    blocks.append(.spacer)
                }
                index += 1
                continue
            }

            // Regular text
            if !currentText.isEmpty { currentText += "\n" }
            currentText += line
            index += 1
        }

        // Handle remaining content
        if openFence != nil {
            blocks.append(.codeBlock(language: codeLanguage, code: codeLines.joined(separator: "\n")))
        } else {
            flushText()
        }

        return blocks
    }

    // MARK: - Table Parsing

    private static func parseTable(lines: [String], startIndex: Int) -> (headers: [String], rows: [[String]], alignments: [TextAlignment], endIndex: Int)? {
        guard startIndex + 1 < lines.count else { return nil }

        let headerLine = lines[startIndex]
        let separatorLine = lines[startIndex + 1]

        // Header must contain pipes
        guard headerLine.contains("|") else { return nil }

        // Separator must be like |---|---| or ---|---
        let headers = parseTableRow(headerLine)
        let separators = parseTableRow(separatorLine)
        guard !headers.isEmpty, separators.count == headers.count,
              separators.allSatisfy({ cell in
                  var dashes = cell[...]
                  if dashes.first == ":" { dashes = dashes.dropFirst() }
                  if dashes.last == ":" { dashes = dashes.dropLast() }
                  return !dashes.isEmpty && dashes.allSatisfy { $0 == "-" }
              }) else { return nil }

        // Collect data rows
        var rows: [[String]] = []
        var currentIndex = startIndex + 2

        while currentIndex < lines.count {
            let rowLine = lines[currentIndex]
            let trimmed = rowLine.trimmingCharacters(in: .whitespaces)

            // Stop if empty line or non-table line
            guard !trimmed.isEmpty, trimmed.contains("|") else { break }
            let cells = parseTableRow(rowLine)
            rows.append(cells)
            currentIndex += 1
        }

        let alignments: [TextAlignment] = separators.map { marker in
            guard marker.hasSuffix(":") else { return .leading }
            return marker.hasPrefix(":") ? .center : .trailing
        }
        return (headers, rows, alignments, currentIndex)
    }

    private static func parseTableRow(_ line: String) -> [String] {
        var cells: [String] = []
        var cell = ""
        var backslashes = 0
        var endsWithDelimiter = false
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let body = trimmed.hasPrefix("|") ? trimmed.dropFirst() : trimmed[...]
        for char in body {
            endsWithDelimiter = char == "|" && backslashes.isMultiple(of: 2)
            if endsWithDelimiter {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                if char == "|" { cell.removeLast() }
                cell.append(char)
            }
            backslashes = char == "\\" ? backslashes + 1 : 0
        }
        if !endsWithDelimiter { cells.append(cell.trimmingCharacters(in: .whitespaces)) }
        return cells
    }

    // MARK: - Line Parsers

    private static func parseHeading(_ line: String) -> (level: Int, content: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var level = 0
        for char in trimmed {
            if char == "#" { level += 1 } else { break }
        }
        guard level >= 1, level <= 6, trimmed.count > level else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " else { return nil }
        let content = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard !content.isEmpty else { return nil }
        return (level, content)
    }

    private static func parseUnorderedListItem(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if (trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ")) {
            return String(trimmed.dropFirst(2))
        }
        return nil
    }

    private static func parseOrderedListItem(_ line: String) -> (Int, String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let dotIndex = trimmed.firstIndex(of: ".") else { return nil }
        let numberPart = trimmed[trimmed.startIndex..<dotIndex]
        guard let number = Int(numberPart), number >= 0 else { return nil }
        let afterDot = trimmed[trimmed.index(after: dotIndex)...]
        guard afterDot.hasPrefix(" ") else { return nil }
        return (number, String(afterDot.dropFirst()))
    }
}

// MARK: - Markdown Block

// MARK: - Render Group

private enum RenderGroup {
    case listItem(indent: Int, marker: String, text: AttributedString)
    case attributedText(AttributedString)
    case blockquote(AttributedString)
    case codeBlock(language: String, code: String)
    case table(headers: [String], rows: [[String]], alignments: [TextAlignment])
    case horizontalRule
}

func parseInlineMarkdown(_ content: String, size: CGFloat = 15, weight: Font.Weight = .regular) -> AttributedString {
    let markdown = sanitizeMarkdownLinkURLs(content)
    guard var result = try? AttributedString(
        markdown: markdown,
        options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    ) else {
        return AttributedString(content)
    }
    // Detect links after parsing so code spans and explicit link destinations remain literal.
    for run in result.runs where run.link == nil && run.inlinePresentationIntent?.contains(.code) != true {
        let value = String(result[run.range].characters)
        guard value.contains("://") else { continue }
        for match in markdownLinkDetector?.matches(in: value, range: NSRange(value.startIndex..., in: value)) ?? [] {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased()),
                  let range = Range(match.range, in: value) else { continue }
            let start = result.characters.index(run.range.lowerBound, offsetBy: value.distance(from: value.startIndex, to: range.lowerBound))
            let end = result.characters.index(start, offsetBy: value[range].count)
            result[start..<end].link = url
        }
    }
    // Apply base font per-run to preserve bold/italic emphasis from markdown parsing
    var codeRanges: [Range<AttributedString.Index>] = []
    for run in result.runs {
        guard let intent = run.inlinePresentationIntent else {
            result[run.range].font = .system(size: ClaudeTheme.messageSize(size), weight: weight)
            continue
        }
        if intent.contains(.code) {
            codeRanges.append(run.range)
        } else {
            let isBold = intent.contains(.stronglyEmphasized)
            let isItalic = intent.contains(.emphasized)
            switch (isBold, isItalic) {
            case (true, true):  result[run.range].font = .system(size: ClaudeTheme.messageSize(size), weight: .bold).italic()
            case (true, false): result[run.range].font = .system(size: ClaudeTheme.messageSize(size), weight: .bold)
            case (false, true): result[run.range].font = .system(size: ClaudeTheme.messageSize(size), weight: weight).italic()
            default:            result[run.range].font = .system(size: ClaudeTheme.messageSize(size), weight: weight)
            }
        }
    }
    // The renderer paints each code span behind its monospaced text.
    for range in codeRanges.reversed() {
        result[range].font = .system(size: ClaudeTheme.messageSize(size - 1), design: .monospaced)
        result[range].foregroundColor = ClaudeTheme.textPrimary
        result[range].baselineOffset = 0.5
    }
    return result
}

/// Keep code in the same selectable text layout as the surrounding sentence.
struct InlineMarkdownText: View {
    private struct CodeSpan: TextAttribute {}

    private struct CodeBackground: TextRenderer {
        let color: Color

        func draw(layout: Text.Layout, in context: inout GraphicsContext) {
            for line in layout {
                for run in line where run[CodeSpan.self] != nil {
                    let bounds = run.typographicBounds.rect.insetBy(dx: -1.5, dy: -0.5)
                    let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
                    context.fill(shape.path(in: bounds), with: .color(color))
                }
                context.draw(line)
            }
        }
    }

    private let value: AttributedString

    init(_ value: AttributedString) {
        self.value = value
    }

    var body: some View {
        if value.runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }) {
            let text = value.runs.reduce(Text(verbatim: "")) { result, run in
                let fragment = Text(AttributedString(value[run.range]))
                let styled = run.inlinePresentationIntent?.contains(.code) == true
                    ? fragment.customAttribute(CodeSpan()) : fragment
                return Text("\(result)\(styled)")
            }
            text.textRenderer(CodeBackground(color: ClaudeTheme.surfaceTertiary))
        } else {
            Text(value)
        }
    }
}

/// Removes incorrectly included characters (such as backticks) from URLs inside markdown links `[text](url)`
func sanitizeMarkdownLinkURLs(_ text: String) -> String {
    let pattern = #"\[([^\]]*)\]\(([^)]*`[^)]*)\)"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
    let range = NSRange(text.startIndex..., in: text)
    var result = text
    for match in regex.matches(in: text, range: range).reversed() {
        guard let fullRange = Range(match.range, in: result),
              let labelRange = Range(match.range(at: 1), in: result),
              let urlRange = Range(match.range(at: 2), in: result) else { continue }
        let label = String(result[labelRange])
        let url = String(result[urlRange]).replacingOccurrences(of: "`", with: "")
        result.replaceSubrange(fullRange, with: "[\(label)](\(url))")
    }
    return result
}

private let markdownLinkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

enum MarkdownBlock: Equatable {
    case heading(level: Int, content: String)
    case text(String)
    case codeBlock(language: String, code: String)
    case unorderedListItem(indent: String, content: String)
    case orderedListItem(indent: String, number: Int, content: String)
    case blockquote(content: String)
    case table(headers: [String], rows: [[String]], alignments: [TextAlignment])
    case horizontalRule
    case spacer
}

// MARK: - Blockquote View

private struct BlockquoteView: View {
    let content: AttributedString

    var body: some View {
        InlineMarkdownText(content)
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 13)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(ClaudeTheme.accent)
                    .frame(width: 3)
            }
    }
}

// MARK: - Table View

private struct MarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]
    let alignments: [TextAlignment]

    var body: some View {
        let readableWidth = CGFloat(headers.count) * ClaudeTheme.messageSize(76)
        ViewThatFits(in: .horizontal) {
            table.frame(minWidth: readableWidth, idealWidth: readableWidth, maxWidth: .infinity)
            ScrollView(.horizontal) {
                table.frame(width: CGFloat(headers.count) * ClaudeTheme.messageSize(114))
            }
        }
    }

    private var table: some View {
        VStack(spacing: 0) {
            tableRow(headers, isHeader: true)
            Divider()
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                tableRow(row, isHeader: false)
                if index + 1 < rows.count { Divider().opacity(0.55) }
            }
        }
        .textSelection(.enabled)
        .padding(.vertical, 4)
    }

    private func tableRow(_ values: [String], isHeader: Bool) -> some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(headers.indices, id: \.self) { index in
                cellView(text: index < values.count ? values[index] : "", isHeader: isHeader, alignment: alignments[index])
                    .frame(width: index == 0 && usesShortLabelColumn ? ClaudeTheme.messageSize(104) : nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private let usesShortLabelColumn: Bool

    init(headers: [String], rows: [[String]], alignments: [TextAlignment]) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
        usesShortLabelColumn = headers.count == 2 && headers[0].count <= 12
            && rows.allSatisfy { ($0.first?.count ?? 0) <= 12 }
    }

    private func cellView(text: String, isHeader: Bool, alignment: TextAlignment) -> some View {
        InlineMarkdownText(parseInlineMarkdown(text, size: 14, weight: isHeader ? .semibold : .regular))
            .multilineTextAlignment(alignment)
            .font(.system(size: ClaudeTheme.messageSize(14), weight: isHeader ? .semibold : .regular))
            .foregroundStyle(ClaudeTheme.textPrimary)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(3)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : alignment == .trailing ? .trailing : .center)
    }
}

// MARK: - Code Block View

struct CodeBlockView: View {
    let language: String
    let code: String
    @State private var isCopied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                if !language.isEmpty {
                    Text(language)
                        .font(.system(size: ClaudeTheme.messageSize(11), weight: .medium, design: .monospaced))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }

                Spacer()

                copyButton
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(ClaudeTheme.codeHeaderBackground)

            Rectangle()
                .fill(ClaudeTheme.border)
                .frame(height: 0.5)

            // Code content
            ScrollView(.horizontal) {
                Text(SyntaxHighlighter.highlight(code, language: language, fontSize: 14))
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ClaudeTheme.codeBackground)
        .clipShape(BubbleStyle.cardShape)
        .overlay(
            BubbleStyle.cardShape
                .strokeBorder(ClaudeTheme.border, lineWidth: 0.5)
        )
    }

    private var copyButton: some View {
        Button {
            copyToClipboard(code, feedback: $isCopied)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                Text(isCopied ? "Copied" : "Copy", bundle: .module)
                    .font(.caption2)
            }
            .foregroundStyle(isCopied ? ClaudeTheme.statusSuccess : ClaudeTheme.textTertiary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - String Extension

private extension String {
    func trimmingTrailingNewlines() -> String {
        var result = self
        while result.hasSuffix("\n") {
            result.removeLast()
        }
        return result
    }
}


// MARK: - Previews

#Preview("Markdown") {
    ScrollView {
        MarkdownContentView(text: """
        # H1 Heading
        ## H2 Subheading
        ### H3 Section heading
        #### H4 Small heading

        This is a **markdown** test. `Inline code` is also supported.

        > This is a blockquote. Use it to emphasize important content.

        - List item 1
        - List item 2
        - **Bold** list item 3

        1. Ordered list
        2. Second item
        3. Third item

        ---

        | Item | Value |
        |------|-------|
        | Swift files | 381 |
        | Total lines | ~55,000 |
        | SwiftUI : UIKit ratio | 87% : 13% |

        ```swift
        func hello() {
            print("Hello, World!")
        }
        ```

        Regular text continues here.
        """)
        .padding()
    }
    .frame(width: 500, height: 600)
    .background(ClaudeTheme.background)
}
