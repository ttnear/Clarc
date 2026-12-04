import SwiftUI
import AppKit
import ClarcCore

/// View that displays the project folder structure as a tree.
struct FileTreeView: View {
    let projectPath: String
    @Binding var searchTrigger: Bool
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @State private var rootListing: FolderListing?
    @State private var isSearching = false
    @State private var searchText = ""
    @State private var showHiddenFiles = false
    @State private var refreshTick = 0
    @FocusState private var isSearchFieldFocused: Bool

    private var scanKey: TreeScanKey {
        TreeScanKey(path: projectPath, hidden: showHiddenFiles, tick: refreshTick)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Text("Files")
                    .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textTertiary)

                Spacer()

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isSearching.toggle()
                        if isSearching {
                            isSearchFieldFocused = true
                        } else {
                            searchText = ""
                        }
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(isSearching ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
                }
                .buttonStyle(.borderless)
                .help("Search Files (⌘F)")

                Button {
                    showHiddenFiles.toggle()
                } label: {
                    Image(systemName: showHiddenFiles ? "eye" : "eye.slash")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(showHiddenFiles ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
                }
                .buttonStyle(.borderless)
                .help(showHiddenFiles ? "Hide Hidden Files" : "Show Hidden Files")

                Button {
                    refreshTick &+= 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .buttonStyle(.borderless)
                .help("Refresh")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            // Search Bar
            if isSearching {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textTertiary)

                    TextField("Search filename...", text: $searchText)
                        .font(.system(size: ClaudeTheme.size(12)))
                        .textFieldStyle(.plain)
                        .focused($isSearchFieldFocused)

                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: ClaudeTheme.size(11)))
                                .foregroundStyle(ClaudeTheme.textTertiary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ClaudeTheme.inputBackground)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .onExitCommand {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isSearching = false
                        searchText = ""
                    }
                }
            }

            ClaudeThemeDivider()

            if isSearching && !searchText.isEmpty {
                FileSearchList(query: searchText, scanKey: scanKey, onFileSelect: openFile, onAddPath: addPathToInput)
                    .id(scanKey)
            } else {
                treeScrollView {
                    DirectoryRows(path: projectPath, depth: 0, scanKey: scanKey, listing: $rootListing,
                                  onFileSelect: openFile, onAddPath: addPathToInput)
                }
            }
        }
        .onChange(of: appState.isStreaming(in: windowState)) { old, new in
            if old && !new { refreshTick &+= 1 }
        }
        .onChange(of: searchTrigger) {
            withAnimation(.easeInOut(duration: 0.15)) {
                isSearching = true
                isSearchFieldFocused = true
            }
        }
    }

    private func openFile(_ node: FileNode) {
        windowState.inspectorFile = PreviewFile(path: node.id, name: node.name)
    }

    private func addPathToInput(_ node: FileNode) {
        let path = "@" + node.id
        if windowState.inputText.isEmpty {
            windowState.inputText = path + " "
        } else {
            windowState.inputText += " " + path + " "
        }
        windowState.requestInputFocus = true
    }

    @ViewBuilder
    private func treeScrollView<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, content: content)
                .padding(.vertical, 4)
        }
    }

}

// MARK: - Tree Scan Key

private struct TreeScanKey: Hashable {
    let path: String
    let hidden: Bool
    let tick: Int
}

private struct FolderListing {
    let key: TreeScanKey
    let result: Result<[FileNode], Error>
}

private struct DirectoryRows: View {
    let path: String
    let depth: Int
    let scanKey: TreeScanKey
    @Binding var listing: FolderListing?
    let onFileSelect: (FileNode) -> Void
    let onAddPath: (FileNode) -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            switch listing?.key == scanKey ? listing?.result : nil {
            case .failure(let error):
                FolderReadFailure(message: error.localizedDescription) { listing = nil }
            case .success(let children):
                ForEach(children) { node in
                    FileNodeRow(node: node, depth: depth, scanKey: scanKey,
                                onFileSelect: onFileSelect, onAddPath: onAddPath)
                }
            case nil:
                ProgressView().controlSize(.small).padding(8)
            }
        }
        .task(id: listing?.key == scanKey ? nil : scanKey) {
            guard listing?.key != scanKey else { return }
            let result: Result<[FileNode], Error>
            do { result = .success(try await FileNode.children(at: path, hidden: scanKey.hidden)) }
            catch { result = .failure(error) }
            if !Task.isCancelled { listing = FolderListing(key: scanKey, result: result) }
        }
    }
}

private struct FolderReadFailure: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message).font(.caption).foregroundStyle(.secondary)
            Button("Retry", action: retry)
        }
        .padding(8)
    }
}

private struct FileSearchList: View {
    let query: String
    let scanKey: TreeScanKey
    let onFileSelect: (FileNode) -> Void
    let onAddPath: (FileNode) -> Void
    @State private var index: FileSearchIndex?
    @State private var matches: [FileNode] = []
    @State private var matchedQuery: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading) {
            if let index {
                if let failure = index.firstFailure {
                    FolderReadFailure(message: failure) { attempt &+= 1 }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if matchedQuery != query {
                            ProgressView().controlSize(.small)
                        } else if matches.isEmpty {
                            if index.firstFailure == nil { Text("No results for '\(query)'").padding(8) }
                        } else {
                            Text("\(matches.count) files").font(.caption).padding(8)
                            ForEach(matches) { node in
                                SearchResultRow(node: node, searchText: query, onFileSelect: onFileSelect, onAddPath: onAddPath)
                            }
                        }
                    }
                }
                .task(id: query) {
                    guard let result = try? await index.matches(query), !Task.isCancelled else { return }
                    matches = result
                    matchedQuery = query
                }
            } else {
                ProgressView().controlSize(.small).padding(8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: attempt) {
            index = nil
            matchedQuery = nil
            let result = try? await FileSearchIndex.build(path: scanKey.path, hidden: scanKey.hidden)
            if !Task.isCancelled { index = result }
        }
    }
}

// MARK: - File Node Row

private struct FileNodeRow: View {
    let node: FileNode
    let depth: Int
    let scanKey: TreeScanKey
    let onFileSelect: (FileNode) -> Void
    let onAddPath: (FileNode) -> Void
    @State private var listing: FolderListing?
    @State private var isExpanded = false
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if node.isDirectory {
                    isExpanded.toggle()
                } else {
                    onFileSelect(node)
                }
            } label: {
                HStack(spacing: 4) {
                    Spacer()
                        .frame(width: CGFloat(depth) * 16)

                    if node.isDirectory {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: ClaudeTheme.size(8)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                            .frame(width: 10)
                    } else {
                        Spacer()
                            .frame(width: 10)
                    }

                    Image(systemName: node.icon)
                        .font(.system(size: ClaudeTheme.size(12)))
                        .foregroundStyle(node.isDirectory ? ClaudeTheme.accent : node.iconColor)
                        .frame(width: 16)

                    Text(node.name)
                        .font(.system(size: ClaudeTheme.size(13), design: node.isDirectory ? .default : .monospaced))
                        .foregroundStyle(node.isDirectory ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                        .lineLimit(1)

                    if listing?.key == scanKey, case let .success(children) = listing?.result {
                        Text("\(children.count)").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                        .frame(width: 8)
                }
                .padding(.vertical, 3)
                .padding(.horizontal, 8)
                .background(isHovered && !node.isDirectory ? ClaudeTheme.sidebarItemHover : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in isHovered = hovering }
            .contextMenu {
                if !node.isDirectory {
                    Button {
                        onAddPath(node)
                    } label: {
                        Label("Add path to message", systemImage: "text.append")
                    }
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.id)])
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }

            if isExpanded {
                DirectoryRows(path: node.id, depth: depth + 1, scanKey: scanKey, listing: $listing,
                              onFileSelect: onFileSelect, onAddPath: onAddPath)
            }
        }
    }
}

// MARK: - Search Result Row

private struct SearchResultRow: View {
    let node: FileNode
    let searchText: String
    let onFileSelect: (FileNode) -> Void
    let onAddPath: (FileNode) -> Void
    @State private var isHovered = false

    /// Extracts the parent folder name from the file path
    private var parentFolder: String {
        let url = URL(fileURLWithPath: node.id)
        return url.deletingLastPathComponent().lastPathComponent
    }

    var body: some View {
        Button {
            onFileSelect(node)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: node.icon)
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(node.iconColor)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 1) {
                    Text(node.name)
                        .font(.system(size: ClaudeTheme.size(13), design: .monospaced))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(1)

                    Text(parentFolder)
                        .font(.system(size: ClaudeTheme.size(12)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .lineLimit(1)
                }

                Spacer()
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 12)
            .background(isHovered ? ClaudeTheme.sidebarItemHover : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in isHovered = hovering }
        .contextMenu {
            Button {
                onAddPath(node)
            } label: {
                Label("Add path to message", systemImage: "text.append")
            }
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.id)])
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        }
    }
}

// MARK: - File Node Model

struct FileNode: Identifiable, Sendable {
    let id: String
    let name: String
    let isDirectory: Bool

    var icon: String {
        if isDirectory { return "folder.fill" }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "js", "jsx", "ts", "tsx": return "chevron.left.forwardslash.chevron.right"
        case "json": return "curlybraces"
        case "md", "txt": return "doc.text"
        case "png", "jpg", "jpeg", "svg", "pdf": return "photo"
        case "css", "scss": return "paintbrush"
        case "html": return "globe"
        case "yaml", "yml", "toml": return "gearshape"
        case "gitignore": return "eye.slash"
        case "xcodeproj", "xcworkspace": return "hammer"
        default: return "doc"
        }
    }

    var iconColor: Color {
        if isDirectory { return ClaudeTheme.accent }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return .orange
        case "js", "jsx": return .yellow
        case "ts", "tsx": return .blue
        case "json": return ClaudeTheme.statusSuccess
        case "css", "scss": return .pink
        case "html": return ClaudeTheme.statusError
        case "png", "jpg", "jpeg", "svg", "pdf": return .purple
        default: return ClaudeTheme.textTertiary
        }
    }

    private nonisolated static let ignoredNames: Set<String> = [
        ".git", ".build", ".swiftpm", "DerivedData",
        "node_modules", ".DS_Store", "Pods",
        "xcuserdata", ".xcodeproj", ".xcworkspace",
    ]

    @concurrent
    static func children(at path: String, hidden: Bool) async throws -> [FileNode] {
        try list(path, hidden: hidden)
    }

    nonisolated static func list(_ path: String, hidden: Bool) throws -> [FileNode] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let entries = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: path), includingPropertiesForKeys: Array(keys),
            options: hidden ? [] : [.skipsHiddenFiles])
        var nodes: [FileNode] = []
        for entry in entries {
            try Task.checkCancellation()
            let name = entry.lastPathComponent
            guard !ignoredNames.contains(name) else { continue }
            let values = try entry.resourceValues(forKeys: keys)
            var directory = values.isDirectory == true
            if values.isSymbolicLink == true {
                var targetIsDir: ObjCBool = false
                _ = FileManager.default.fileExists(atPath: entry.path, isDirectory: &targetIsDir)
                directory = targetIsDir.boolValue
            }
            nodes.append(FileNode(id: entry.path, name: name, isDirectory: directory))
        }
        return nodes.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

nonisolated struct FileSearchIndex: Sendable {
    var files: [FileNode] = []
    var firstFailure: String?

    @concurrent
    static func build(path: String, hidden: Bool) async throws -> Self {
        var index = Self()
        // Track ancestors per branch so links remain searchable without following cycles.
        var pending: [(String, Set<String>)] = [(path, [])]
        while let (folder, ancestors) = pending.popLast() {
            try Task.checkCancellation()
            let resolved = URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardizedFileURL.path
            guard !ancestors.contains(resolved) else { continue }
            do {
                let nodes = try FileNode.list(folder, hidden: hidden)
                let lineage = ancestors.union([resolved])
                for node in nodes where !node.isDirectory { index.files.append(node) }
                for node in nodes.reversed() where node.isDirectory { pending.append((node.id, lineage)) }
            } catch {
                try Task.checkCancellation()
                if index.firstFailure == nil { index.firstFailure = folder + "\n" + error.localizedDescription }
            }
        }
        return index
    }

    @concurrent
    func matches(_ query: String) async throws -> [FileNode] {
        let needle = query.lowercased()
        return try files.filter { file in
            try Task.checkCancellation()
            return file.name.lowercased().contains(needle)
        }
    }
}

#Preview {
    FileTreeView(projectPath: "/Users/jmlee/workspace/Clarc", searchTrigger: .constant(false))
        .frame(width: 280, height: 400)
}
