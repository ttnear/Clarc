import ImageIO
import SwiftUI
import ClarcCore

struct ToolResultView: View {
    let toolCall: ToolCall
    var isMessageStreaming: Bool = false
    @State private var isExpanded: Bool
    @State private var isDiffExpanded = false
    @Environment(WindowState.self) private var windowState

    /// Lowercased tool name (avoids repeated lowercased() calls)
    private let toolNameLower: String

    init(toolCall: ToolCall, isMessageStreaming: Bool = false, compactWorkDetail: Bool = false) {
        self.toolCall = toolCall
        self.isMessageStreaming = isMessageStreaming
        let lower = toolCall.name.lowercased()
        self.toolNameLower = lower
        let category = ToolCategory(toolName: lower)
        // Transient tools collapse on completion. Command failures open only on request.
        self._isExpanded = State(initialValue:
            !toolCall.isCommandFailure && (toolCall.isError || lower == "imageview" || lower == "imagegeneration"
                || (!compactWorkDetail && (lower == "edit" || lower == "multiedit"))
                || (category.isTransient && isMessageStreaming && toolCall.result == nil))
        )
    }

    /// Description input for the Agent tool
    private var agentDescription: String? {
        guard toolNameLower == "agent" else { return nil }
        return toolCall.input["description"]?.stringValue
    }

    /// Agent header title: "type: description" format
    private var agentDisplayTitle: String {
        let agentType = toolCall.input["subagent_type"]?.stringValue
        let desc = toolCall.input["description"]?.stringValue
        if let type = agentType, let desc {
            return "\(type): \(desc)"
        }
        return desc ?? agentType ?? "Agent"
    }

    /// Skill name for the Skill tool
    private var skillName: String? {
        guard toolNameLower == "skill" else { return nil }
        return toolCall.input["skill"]?.stringValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header + Input summary (both clickable)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: sfSymbol)
                            .font(.system(size: ClaudeTheme.messageSize(13), weight: .medium))
                            .foregroundStyle(iconColor)
                            .frame(width: 16, height: 16)

                        if toolNameLower == "agent" {
                            Text(agentDisplayTitle)
                                .font(.system(size: ClaudeTheme.messageSize(13), weight: .medium))
                                .foregroundStyle(ClaudeTheme.textPrimary)
                        } else if let skillName = skillName {
                            Text(skillName)
                                .font(.system(size: ClaudeTheme.messageSize(13), weight: .medium))
                                .foregroundStyle(ClaudeTheme.textPrimary)
                        } else {
                            Text(toolCall.isCodexJavaScriptCall ? (toolCall.input["arguments"]?["title"]?.stringValue ?? toolCall.name) : toolCall.name)
                                .font(.system(size: ClaudeTheme.messageSize(13), weight: .medium))
                                .foregroundStyle(ClaudeTheme.textPrimary)
                        }

                        Spacer()

                        if toolCall.isError {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(ClaudeTheme.statusError)
                                .font(.caption)
                                .accessibilityLabel("Error occurred")
                        } else if toolCall.result != nil {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(ClaudeTheme.statusSuccess)
                                .font(.caption)
                                .accessibilityLabel("Completed")
                        } else if isMessageStreaming {
                            ProgressView()
                                .controlSize(.mini)
                                .accessibilityLabel("Running")
                        } else {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(ClaudeTheme.textTertiary)
                                .font(.caption)
                                .accessibilityLabel("Interrupted")
                        }

                        if toolCall.hasNonEmptyResult || hasExpandableContent {
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption2)
                                .foregroundStyle(ClaudeTheme.textTertiary)
                        }
                    }

                    if !toolCall.isCodexJavaScriptCall && (!toolCall.isCommandFailure || isExpanded) {
                        inputSummaryView
                            .lineLimit(isExpanded ? nil : 1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!toolCall.hasNonEmptyResult && !hasExpandableContent)

            // Expanded detail
            if isExpanded {
                if isImageTool, !toolCall.isError, toolCall.input["failure"]?.objectValue == nil {
                    ClaudeThemeDivider()
                    ToolImagePreview(url: imageURL)
                        .id(imageURL)
                } else if !toolCall.isError, isEditTool, let oldStr = toolCall.input["old_string"]?.stringValue,
                   let newStr = toolCall.input["new_string"]?.stringValue {
                    ClaudeThemeDivider()
                    editDiffView(oldString: oldStr, newString: newStr)
                } else if let result = toolCall.result, !result.isEmpty {
                    ClaudeThemeDivider()

                    ScrollView {
                        Text(result)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(toolCall.isError ? ClaudeTheme.statusError : ClaudeTheme.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 200)
                }
            }
        }
        .bubbleStyle(toolCall.isError && (!toolCall.isCommandFailure || isExpanded) ? .toolError : .tool)
        .onChange(of: toolCall.result != nil || toolCall.isCommandFailure) { _, didFinish in
            guard ToolCategory(toolName: toolNameLower).isTransient, didFinish else { return }
            isExpanded = toolCall.isError && !toolCall.isCommandFailure
        }
    }

    // MARK: - Edit Diff

    private var isImageTool: Bool { toolNameLower == "imageview" || toolNameLower == "imagegeneration" }

    private var imageURL: URL? {
        guard let path = toolCall.input[toolNameLower == "imagegeneration" ? "savedPath" : "path"]?.stringValue, !path.isEmpty else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        guard let project = windowState.selectedProject else { return nil }
        return URL(fileURLWithPath: project.path, isDirectory: true).appendingPathComponent(expanded)
    }

    private var isEditTool: Bool {
        toolNameLower == "edit" || toolNameLower == "multiedit" || toolNameLower == "multi_edit"
    }

    private var hasExpandableContent: Bool {
        (toolCall.isCommandFailure && toolCall.input["command"]?.stringValue != nil)
            || isImageTool || isEditTool && toolCall.input["old_string"]?.stringValue != nil
            && toolCall.input["new_string"]?.stringValue != nil
    }

    private func editHunksFromToolInput() -> [PreviewFile.EditHunk] {
        if toolNameLower == "edit",
           let old = toolCall.input["old_string"]?.stringValue,
           let new = toolCall.input["new_string"]?.stringValue {
            return [PreviewFile.EditHunk(oldString: old, newString: new)]
        }
        if let edits = toolCall.input["edits"]?.arrayValue {
            return edits.compactMap { entry in
                guard let obj = entry.objectValue,
                      let old = obj["old_string"]?.stringValue,
                      let new = obj["new_string"]?.stringValue else { return nil }
                return PreviewFile.EditHunk(oldString: old, newString: new)
            }
        }
        return []
    }

    private func editDiffView(oldString: String, newString: String) -> some View {
        let (trimmedOld, trimmedNew) = stripCommonIndent(
            old: oldString.components(separatedBy: .newlines),
            new: newString.components(separatedBy: .newlines)
        )
        let removedLines = trimmedOld.map { ("-", $0, false) }
        let addedLines = trimmedNew.map { ("+", $0, true) }
        let allLines = removedLines + addedLines

        let collapseThreshold = 12
        let needsToggle = allLines.count > collapseThreshold
        let visibleLines = needsToggle && !isDiffExpanded
            ? Array(allLines.prefix(collapseThreshold))
            : allLines

        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(visibleLines.enumerated()), id: \.offset) { _, item in
                let (prefix, text, isAdded) = item
                Text(prefix + " " + text)
                    .font(.system(size: ClaudeTheme.messageSize(12), design: .monospaced))
                    .foregroundStyle(isAdded ? ClaudeTheme.statusSuccess : ClaudeTheme.statusError)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 1)
                    .background((isAdded ? ClaudeTheme.statusSuccess : ClaudeTheme.statusError).opacity(0.06))
            }

            if needsToggle {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { isDiffExpanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Group {
                            if isDiffExpanded {
                                Text("Show less", bundle: .module)
                            } else {
                                Text("Show more", bundle: .module)
                            }
                        }
                        .font(.system(size: ClaudeTheme.messageSize(12), weight: .medium))
                        Image(systemName: isDiffExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: ClaudeTheme.messageSize(10), weight: .medium))
                    }
                    .foregroundStyle(ClaudeTheme.textTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
                            .fill(ClaudeTheme.surfacePrimary.opacity(0.6))
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .textSelection(.enabled)
    }

    // MARK: - Helpers

    private var sfSymbol: String {
        switch toolNameLower {
        case "imageview", "imagegeneration": return "photo"
        case "agent":      return "cpu"
        case "read":       return "doc.text"
        case "grep":       return "magnifyingglass"
        case "glob":       return "magnifyingglass"
        case "write":      return "square.and.pencil"
        case "multiedit",
             "multi_edit": return "pencil"
        case "bash":       return "terminal"
        case "notebookedit": return "book.and.wrench"
        case InteractiveTerminalState.toolName: return "apple.terminal"
        default:           return ToolCategory(toolName: toolNameLower).sfSymbol
        }
    }

    private var iconColor: Color {
        switch toolNameLower {
        case "agent", "bash",
             InteractiveTerminalState.toolName: return ClaudeTheme.accent
        case "edit", "multiedit", "multi_edit",
             "write", "notebookedit": return ClaudeTheme.statusWarning
        case "read", "grep", "glob": return ClaudeTheme.textSecondary
        default:
            switch ToolCategory(toolName: toolNameLower) {
            case .execution: return ClaudeTheme.accent
            case .fileModification: return ClaudeTheme.statusWarning
            case .readOnly: return ClaudeTheme.textSecondary
            case .mcp, .unknown: return ClaudeTheme.textTertiary
            }
        }
    }

    @ViewBuilder
    private func fileActionLink(label: String, color: Color = ClaudeTheme.textSecondary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: ClaudeTheme.messageSize(12)))
                .foregroundStyle(color)
                .underline()
        }
        .buttonStyle(.plain)
        .pointerCursorOnHover()
    }

    @ViewBuilder
    private var inputSummaryView: some View {
        if isEditTool || toolNameLower == "write",
           let filePath = toolCall.input["file_path"]?.stringValue {
            let fileName = URL(fileURLWithPath: filePath).lastPathComponent
            HStack(spacing: 0) {
                Text("\(toolDescriptionPrefix) — ")
                    .font(.system(size: ClaudeTheme.messageSize(12)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                fileActionLink(label: fileName, color: ClaudeTheme.accent) {
                    windowState.inspectorFile = PreviewFile(path: filePath, name: fileName)
                }
                if isEditTool, toolCall.result != nil {
                    let hunks = editHunksFromToolInput()
                    if !hunks.isEmpty {
                        Text(" · ")
                            .font(.system(size: ClaudeTheme.messageSize(12)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                        fileActionLink(label: "diff") {
                            windowState.diffFile = PreviewFile(
                                path: filePath,
                                name: fileName,
                                editHunks: hunks
                            )
                        }
                    }
                }
            }
        } else {
            inputSummary
                .font(.system(size: ClaudeTheme.messageSize(12)))
                .foregroundStyle(ClaudeTheme.textSecondary)
        }
    }

    private var inputSummary: Text {
        if isImageTool, let url = imageURL { return Text(verbatim: url.lastPathComponent) }
        if toolNameLower == "agent" {
            if let desc = toolCall.input["description"]?.stringValue {
                return Text(verbatim: desc)
            }
            if let prompt = toolCall.input["prompt"]?.stringValue {
                let truncated = prompt.count > 60 ? String(prompt.prefix(60)) + "..." : prompt
                return Text(verbatim: truncated)
            }
            return toolDescriptionPrefix
        }

        if toolNameLower == "skill" {
            if let name = toolCall.input["skill"]?.stringValue {
                return Text("\(toolDescriptionPrefix) — \(name)")
            }
            return toolDescriptionPrefix
        }

        if let filePath = toolCall.input["file_path"]?.stringValue {
            let fileName = URL(fileURLWithPath: filePath).lastPathComponent
            return Text("\(toolDescriptionPrefix) — \(fileName)")
        }
        if let command = toolCall.input["command"]?.stringValue {
            return Text("\(toolDescriptionPrefix) — \(command.count > 50 ? String(command.prefix(50)) + "..." : command)")
        }
        if let pattern = toolCall.input["pattern"]?.stringValue {
            return Text("\(toolDescriptionPrefix) — '\(pattern)'")
        }
        if let path = toolCall.input["path"]?.stringValue {
            let fileName = URL(fileURLWithPath: path).lastPathComponent
            return Text("\(toolDescriptionPrefix) — \(fileName)")
        }

        return toolDescriptionPrefix
    }

    private var toolDescriptionPrefix: Text {
        switch toolNameLower {
        case "read": Text("Read file", bundle: .module)
        case "edit": Text("Edit file", bundle: .module)
        case "write": Text("Create new file", bundle: .module)
        case "bash": Text("Run command", bundle: .module)
        case "glob": Text("Find files", bundle: .module)
        case "grep": Text("Search in code", bundle: .module)
        case "multiedit": Text("Edit multiple locations", bundle: .module)
        case "notebookedit": Text("Edit notebook", bundle: .module)
        case "agent": Text("Subagent", bundle: .module)
        case "skill": Text("Skill", bundle: .module)
        case InteractiveTerminalState.toolName: Text("Interactive terminal", bundle: .module)
        default: Text(verbatim: toolCall.name)
        }
    }
}

private struct ToolImagePreview: View {
    let url: URL?
    @State private var image: CGImage?
    @State private var finished = false

    var body: some View {
        Group {
            if let image, let url {
                Link(destination: url) {
                    Image(image, scale: 1, label: Text(verbatim: url.lastPathComponent))
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium))
                        .frame(maxHeight: 360)
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: url.path))
            } else if finished {
                Label {
                    Text("Image unavailable", bundle: .module)
                } icon: {
                    Image(systemName: "photo")
                }
                .foregroundStyle(ClaudeTheme.textSecondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            if let url {
                let thumbnail = await Task.detached(priority: .utility) {
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil as CGImage? }
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1600,
                        kCGImageSourceShouldCacheImmediately: true
                    ]
                    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                }.value
                guard !Task.isCancelled else { return }
                image = thumbnail
            }
            finished = true
        }
    }
}
