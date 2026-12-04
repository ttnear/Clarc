import SwiftUI
import UniformTypeIdentifiers
import ClarcCore
import ClarcChatKit

struct MainView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @State private var showGitHubSheet = false
    @State private var showFilePicker = false
    @Environment(\.openSettings) private var openSettings
    @State private var sidebarTab: SidebarTab = .history
    @State private var fileSearchTrigger = false
    @State private var inspectorStarted = false
    @State private var terminalSessions = InspectorTerminalSessions()
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var projectToDelete: Project? = nil
    @State private var projectToRename: Project? = nil
    @State private var renameText: String = ""

    enum SidebarTab: String, CaseIterable {
        case history = "History"
        case files = "Files"

        var icon: String {
            switch self {
            case .files: "folder"
            case .history: "clock"
            }
        }
    }

    var body: some View {
        if !appState.onboardingCompleted {
            OnboardingView()
        } else {
            HSplitView {
                mainSplit

                if appState.inspectorPosition == .right, inspectorStarted {
                    InspectorPanel(position: .right, sessions: terminalSessions)
                }
            }
        }
    }

    // MARK: - Main Split (sidebar + chat detail)

    private var mainSplit: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarContent
        } detail: {
            detailContent
        }
        .background {
            Button("") {
                columnVisibility = (columnVisibility == .all) ? .detailOnly : .all
            }
            .keyboardShortcut("3", modifiers: .command)
            .hidden()
        }
        .id(appState.themeRevision)
        .onChange(of: appState.projects.map(\.id)) { _, ids in
            terminalSessions.retainProjects(ids)
        }
        .onChange(of: windowState.showInspector, initial: true) { _, isShowing in
            if isShowing, !inspectorStarted { inspectorStarted = true }
        }
        .onChange(of: appState.focusMode) { _, newValue in
            windowState.focusMode = newValue
        }
        .onAppear {
            windowState.focusMode = appState.focusMode
        }
        .navigationTitle({
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
            let base = "Clarc(\(appVersion))"
            if (windowState.sessionModel ?? appState.selectedModel).hasPrefix(CodexService.prefix) { return base + " — Codex" }
            if let cliVersion = appState.claudeVersion {
                return "\(base) — CC \(cliVersion)"
            }
            return base
        }())
        .toolbar {
            if columnVisibility != .detailOnly {
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button {
                        showGitHubSheet = true
                    } label: {
                        Image("GitHubMark")
                            .resizable()
                            .frame(width: 18, height: 18)
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    .help(appState.isLoggedIn ? "Manage GitHub Repos" : "Connect GitHub")

                    Button {
                        showFilePicker = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: ClaudeTheme.size(16)))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    .help("Add Project")
                    .fileImporter(
                        isPresented: $showFilePicker,
                        allowedContentTypes: [.folder],
                        allowsMultipleSelection: false
                    ) { result in
                        handleFolderSelection(result)
                    }
                }

            }
        }
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            if windowState.selectedProject != nil {
                ClaudeSegmentedControl(selection: $sidebarTab)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)

                switch sidebarTab {
                case .files:
                    FileTreeView(projectPath: windowState.selectedProject!.path, searchTrigger: $fileSearchTrigger)
                case .history:
                    HistoryListView()
                }
            } else {
                HistoryListView()
            }

            if windowState.selectedProject != nil {
                SidebarTabShortcuts(sidebarTab: $sidebarTab, fileSearchTrigger: $fileSearchTrigger, columnVisibility: $columnVisibility)
            }

            ClaudeThemeDivider()

            if let project = windowState.selectedProject {
                GitStatusView(projectPath: project.path)
            }
        }
        .background(ClaudeTheme.sidebarBackground)
        .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 360)
        .sheet(isPresented: $showGitHubSheet) {
            GitHubSheet()
        }
    }

    // MARK: - Chat Toolbar Area (moved from old ChatView)

    @Environment(\.openWindow) private var openWindow

    private var chatToolbarArea: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    // isSelected is computed here and passed as a value so ProjectTabButton.body
                    // does not access windowState.selectedProject — only the 2 changed buttons re-render.
                    ForEach(appState.projects) { project in
                        ProjectTabButton(
                            project: project,
                            isSelected: windowState.selectedProject?.id == project.id,
                            projectToDelete: $projectToDelete,
                            projectToRename: $projectToRename,
                            renameText: $renameText
                        )
                        .id(project.id)
                    }
                }
            }
            .onChange(of: windowState.selectedProject?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(ClaudeTheme.sidebarBackground)
        .confirmationDialog(
            "Delete \"\(projectToDelete?.name ?? "")\"?",
            isPresented: Binding(
                get: { projectToDelete != nil },
                set: { if !$0 { projectToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let project = projectToDelete {
                    Task { await appState.deleteProject(project, in: windowState) }
                }
                projectToDelete = nil
            }
            Button("Cancel", role: .cancel) { projectToDelete = nil }
        } message: {
            Text("This will remove the project from Clarc. The files on disk will not be deleted.")
        }
        .sheet(item: $projectToRename) { project in
            RenameProjectSheet(name: $renameText) {
                Task { await appState.renameProject(project, to: renameText) }
            }
        }
    }

    // MARK: - Detail

    @AppStorage("inspectorBottomHeight") private var bottomInspectorHeight: Double = 280

    private var chatCore: some View {
        VStack(spacing: 0) {
            chatToolbarArea
            ClaudeThemeDivider()
            ChatView {
                ChatToolbarControls(placement: .composer)
            }
        }
        .modifier(ChatDetailModifiers())
    }

    @ViewBuilder
    private var chatColumn: some View {
        if appState.inspectorPosition == .bottom {
            VStack(spacing: 0) {
                chatCore
                if inspectorStarted, windowState.showInspector {
                    BottomInspectorDivider(height: $bottomInspectorHeight)
                    InspectorPanel(position: .bottom, sessions: terminalSessions)
                        .frame(maxWidth: .infinity, minHeight: CGFloat(bottomInspectorHeight), maxHeight: CGFloat(bottomInspectorHeight))
                }
            }
        } else {
            chatCore
        }
    }

    private var detailContent: some View {
        Group {
            if windowState.selectedProject != nil {
                chatColumn
            } else if !windowState.isInitialized {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ClaudeTheme.background)
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "sparkle")
                        .font(.system(size: ClaudeTheme.size(48)))
                        .foregroundStyle(ClaudeTheme.accent)

                    Text("Select a Project")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(ClaudeTheme.textPrimary)

                    Text("Select a project from the sidebar or add a new one.")
                        .font(.subheadline)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ClaudeTheme.background)
            }
        }
        .sheet(item: Bindable(windowState).inspectorFile) { file in
            FileInspectorView(filePath: file.path, fileName: file.name)
                .frame(minWidth: 580, idealWidth: 960, maxWidth: 1920,
                       minHeight: 360, idealHeight: 640, maxHeight: 1200)
        }
        .sheet(item: Bindable(windowState).diffFile) { file in
            FileDiffView(filePath: file.path, fileName: file.name, editHunks: file.editHunks)
                .frame(minWidth: 580, idealWidth: 960, maxWidth: 1920,
                       minHeight: 360, idealHeight: 640, maxHeight: 1200)
        }
        .alert("Error", isPresented: Bindable(windowState).showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(LocalizedStringKey(windowState.errorMessage ?? ""))
        }
        .focusedValue(\.startNewChat) {
            appState.startNewChat(in: windowState)
        }
        // Toolbar is in an isolated struct so NSToolbar does not re-layout on project switches.
        .background {
            DetailToolbar()
        }
    }

    // MARK: - Folder Selection

    private func handleFolderSelection(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        Task { await appState.addProjectFromFolder(url, in: windowState) }
    }
}

// MARK: - Detail Toolbar (isolated struct — no selectedProject dependency, prevents NSToolbar re-layout on project switch)

struct DetailToolbar: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear
            .toolbar {
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button {
                        appState.startNewChat(in: windowState)
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .help("New Chat")

                    Button {
                        windowState.showInspector.toggle()
                    } label: {
                        Image(systemName: appState.inspectorPosition == .bottom ? "inset.filled.bottomthird.rectangle" : "sidebar.trailing")
                    }
                    .help("Toggle Inspector")
                    .keyboardShortcut("4", modifiers: .command)

                    Button {
                        openSettings()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .help("Settings")
                }
            }
    }
}

// MARK: - Project Tab Button (isolated — isSelected passed as value, body reads no @Observable properties)

struct ProjectTabButton: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.openWindow) private var openWindow

    let project: Project
    let isSelected: Bool
    @Binding var projectToDelete: Project?
    @Binding var projectToRename: Project?
    @Binding var renameText: String

    var body: some View {
        Button {
            appState.selectProject(project, in: windowState)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "folder.fill")
                    .font(.system(size: ClaudeTheme.size(11)))
                Text(project.name)
                    .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isSelected ? ClaudeTheme.surfaceTertiary : Color.clear,
                in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onTapGesture(count: 2) {
            openWindow(id: "project-window", value: ProjectWindowValue(projectId: project.id, instanceId: UUID()))
        }
        .contextMenu {
            Button {
                renameText = project.name
                projectToRename = project
            } label: {
                Label("Rename Project", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                projectToDelete = project
            } label: {
                Label("Delete Project", systemImage: "trash")
            }
        }
    }
}

// MARK: - Inspector Tab Control

struct InspectorTabControl: View {
    @Binding var selection: InspectorTab
    var onTabClick: (InspectorTab) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(InspectorTab.allCases, id: \.self) { tab in
                Button {
                    selection = tab
                    onTabClick(tab)
                } label: {
                    Text(LocalizedStringKey(tab.rawValue))
                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                        .foregroundStyle(selection == tab ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                        .background(
                            selection == tab ? ClaudeTheme.inputBackground : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .padding(2)
        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
    }
}

// MARK: - Inspector Panel

struct InspectorPanel: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    var position: InspectorPosition = .right
    let sessions: InspectorTerminalSessions
    @State private var terminalResetID: UUID? = nil
    @State private var memoClearID: UUID? = nil
    @State private var terminalFocusID: UUID? = nil
    @State private var memoFocusID: UUID? = nil

    private var showBoth: Bool { appState.inspectorShowBoth }

    private func bumpFocus(for tab: InspectorTab) {
        switch tab {
        case .terminal: terminalFocusID = UUID()
        case .memo: memoFocusID = UUID()
        }
    }

    private func resetTerminal() {
        // Replace only this terminal so split divider positions are preserved.
        guard let project = windowState.selectedProject else { return }
        sessions.reset(project.id)
        terminalResetID = UUID()
    }

    var body: some View {
        content
            .background(ClaudeTheme.sidebarBackground)
            .modifier(InspectorPositionModifier(position: position, visible: windowState.showInspector))
            .onChange(of: windowState.inspectorTab) { _, newTab in
                if !showBoth { bumpFocus(for: newTab) }
            }
            .onChange(of: windowState.showInspector) { _, isShowing in
                guard isShowing else { return }
                if showBoth {
                    bumpFocus(for: .memo)
                } else {
                    bumpFocus(for: windowState.inspectorTab)
                }
            }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if showBoth {
            Group {
                if position == .bottom {
                    // Bottom dock: memo on the left, terminal on the right, draggable divider.
                    HSplitView {
                        memoView
                            .frame(minWidth: 160, idealWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                        terminalView
                            .frame(minWidth: 160, idealWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                            .background(ClaudeTheme.codeBackground)
                    }
                } else {
                    // Right dock: memo on top, terminal on the bottom, draggable divider.
                    VSplitView {
                        memoView.frame(maxWidth: .infinity, minHeight: 100, idealHeight: 300, maxHeight: .infinity)
                        terminalView
                            .frame(maxWidth: .infinity, minHeight: 100, idealHeight: 300, maxHeight: .infinity)
                            .background(ClaudeTheme.codeBackground)
                    }
                }
            }
        } else {
            // The window owns the terminal while the memo tab is visible.
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    InspectorTabControl(
                        selection: Bindable(windowState).inspectorTab,
                        onTabClick: { tab in bumpFocus(for: tab) }
                    )
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                ZStack {
                    terminalView
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ClaudeTheme.codeBackground)
                        .opacity(windowState.inspectorTab == .terminal ? 1 : 0)
                        .allowsHitTesting(windowState.inspectorTab == .terminal)
                        .accessibilityHidden(windowState.inspectorTab != .terminal)
                    memoView
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(windowState.inspectorTab == .memo ? 1 : 0)
                        .allowsHitTesting(windowState.inspectorTab == .memo)
                        .accessibilityHidden(windowState.inspectorTab != .memo)
                }
            }
        }
    }

    @ViewBuilder
    private var terminalView: some View {
        if let project = windowState.selectedProject, windowState.showInspector,
           showBoth || windowState.inspectorTab == .terminal {
            EmbeddedTerminalView(
                executable: "/bin/zsh",
                arguments: ["-il"],
                currentDirectory: project.path,
                process: sessions.process(for: project.id),
                focusOnAttach: !showBoth,
                focusTrigger: terminalFocusID
            )
            .id(project.id)
            .id(terminalResetID)
            .padding(8)
            .overlay(alignment: .bottomTrailing) {
                Button(action: resetTerminal) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                        .frame(width: 26, height: 26)
                        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ClaudeTheme.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("Reset Terminal")
                .padding(14)
            }
        }
    }

    @ViewBuilder
    private var memoView: some View {
        InspectorMemoPanel(projectId: windowState.selectedProject?.id,
                           clearTrigger: memoClearID,
                           focusTrigger: memoFocusID,
                           onClear: { memoClearID = UUID() })
    }
}

/// Right dock: collapses width when hidden. Bottom dock: fills available width (height managed externally).
private struct InspectorPositionModifier: ViewModifier {
    let position: InspectorPosition
    let visible: Bool

    func body(content: Content) -> some View {
        Group {
            if position == .right {
                content
                    .frame(minWidth: visible ? 380 : 0, maxWidth: visible ? .infinity : 0)
                    .opacity(visible ? 1 : 0)
                    .clipped()
            } else {
                content.frame(maxWidth: .infinity)
            }
        }
    }
}

struct BottomInspectorDivider: View {
    @Binding var height: Double
    @State private var isHovering = false
    @State private var dragStartHeight: Double? = nil

    var body: some View {
        Rectangle()
            .fill(isHovering ? ClaudeTheme.accent.opacity(0.4) : ClaudeTheme.border)
            .frame(maxWidth: .infinity, minHeight: 4, maxHeight: 4)
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
                if hovering { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture()
                    .onChanged { value in
                        if dragStartHeight == nil { dragStartHeight = height }
                        let newHeight = (dragStartHeight ?? height) - value.translation.height
                        height = max(100, min(600, newHeight))
                    }
                    .onEnded { _ in dragStartHeight = nil }
            )
    }
}

private struct InspectorIconButton: View {
    var systemName: String = "arrow.counterclockwise"
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Claude Segmented Control

struct ClaudeSegmentedControl: View {
    @Binding var selection: MainView.SidebarTab

    var body: some View {
        HStack(spacing: 2) {
            ForEach(MainView.SidebarTab.allCases, id: \.self) { tab in
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { selection = tab }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tab.icon)
                            .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                        Text(LocalizedStringKey(tab.rawValue))
                            .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                    .foregroundStyle(selection == tab ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                    .background(
                        selection == tab ? ClaudeTheme.inputBackground : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .padding(2)
        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
    }
}

// MARK: - Sidebar Tab Shortcuts

struct SidebarTabShortcuts: View {
    @Binding var sidebarTab: MainView.SidebarTab
    @Binding var fileSearchTrigger: Bool
    @Binding var columnVisibility: NavigationSplitViewVisibility

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .background {
                Button("") {
                    withAnimation(.easeInOut(duration: 0.15)) { sidebarTab = .files }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { fileSearchTrigger.toggle() }
                }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()

                Button("") {
                    columnVisibility = .all
                    withAnimation(.easeInOut(duration: 0.15)) { sidebarTab = .history }
                }
                .keyboardShortcut("1", modifiers: .command)
                .hidden()

                Button("") {
                    columnVisibility = .all
                    withAnimation(.easeInOut(duration: 0.15)) { sidebarTab = .files }
                }
                .keyboardShortcut("2", modifiers: .command)
                .hidden()
            }
    }
}

// MARK: - Shared Chat UI Components

func effortDisplayName(_ effort: String) -> String {
    switch effort {
    case "low": return "Low"
    case "medium": return "Medium"
    case "high": return "High"
    case "xhigh": return "Extra High"
    case "max": return "Max"
    case "ultracode": return "Ultracode"
    default: return effort.capitalized
    }
}

private struct ClaudeUltracodeToggle: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    let model: String

    var body: some View {
        if appState.supportsUltracode(for: model) {
            Toggle("Ultracode", isOn: Binding(
                get: { windowState.sessionEffort == "ultracode" },
                set: { appState.setSessionEffort($0 ? "ultracode" : nil, in: windowState) }
            ))
            .help("Multi-agent workflows with xhigh reasoning")
        }
    }
}

struct ModelSpeedPicker: View {
    @Environment(AppState.self) private var appState
    let model: String

    var placement: ChatToolbarControlsPlacement?

    var body: some View {
        if let fast = appState.claudeFastMode(for: model) {
            speedControl(title: fast ? "Fast" : "Standard") {
                Picker("Speed", selection: Binding(get: { fast }, set: { appState.setClaudeFastMode($0, for: model) })) {
                    Text("Standard").tag(false)
                    Text("Fast").tag(true)
                }
            }
        } else if let entry = appState.codexModel(for: model), !entry.serviceTiers.isEmpty {
            let speed = appState.speed(for: model)
            let title = speed == "default" ? "Standard" : entry.serviceTiers.first { $0.id == speed }?.name ?? "Default Speed"
            speedControl(title: title) {
                Picker("Speed", selection: Binding(
                    get: { appState.speed(for: model) },
                    set: { appState.setSpeed($0, for: model) }
                )) {
                    Text("Default Speed").tag(nil as String?)
                    Text("Standard").tag(Optional("default"))
                    ForEach(entry.serviceTiers) { tier in
                        Text(tier.name).tag(Optional(tier.id))
                            .help(tier.description)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func speedControl(title: String, @ViewBuilder picker: () -> some View) -> some View {
        if let placement {
            Menu {
                Section("Speed") {
                    picker().pickerStyle(.inline).labelsHidden()
                }
            } label: {
                switch placement {
                case .composer: ComposerControlLabel(title: title, isAccent: false)
                case .toolbar: ToolbarChipLabel(title: title)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Speed")
        } else {
            picker().pickerStyle(.menu).fixedSize()
        }
    }
}

enum ChatToolbarControlsPlacement {
    case toolbar
    case composer
}

struct ChatToolbarControls: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    let placement: ChatToolbarControlsPlacement

    init(placement: ChatToolbarControlsPlacement = .toolbar) {
        self.placement = placement
    }

    private var effectiveMode: PermissionMode { windowState.sessionPermissionMode ?? appState.defaultPermissionMode(for: effectiveModel) }
    private var effectiveModel: String { windowState.sessionModel ?? appState.selectedModel }

    private var effortTitle: String {
        let effort = appState.validatedEffort(windowState.sessionEffort, for: effectiveModel)
            ?? appState.defaultEffort(for: effectiveModel)
        return effort.map(effortDisplayName) ?? "Auto Effort"
    }

    var body: some View {
        if placement == .composer {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { controlMenus }
                    .fixedSize()
                Menu {
                    controlMenus
                } label: {
                    Label(appState.modelDisplayName(effectiveModel), systemImage: "slider.horizontal.3")
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            HStack(spacing: 4) { controlMenus }
        }
    }

    @ViewBuilder
    private var controlMenus: some View {
        Menu {
            Section("Permission Mode") {
                ForEach(PermissionMode.allCases, id: \.self) { mode in
                    Button {
                        appState.setSessionPermissionMode(mode, in: windowState)
                    } label: {
                        Text(LocalizedStringKey(mode.displayName))
                        if effectiveMode == mode { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            controlLabel(
                title: effectiveMode.displayName,
                isAccent: placement == .composer
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Permission mode: \(effectiveMode.displayName)")

        Menu {
            Section("Model Picker") {
                Picker("Model Picker", selection: Binding(
                    get: { effectiveModel },
                    set: { appState.setSessionModel($0, in: windowState) }
                )) {
                    let models = appState.availableModels
                    ForEach(models.contains(effectiveModel) ? models : [effectiveModel] + models, id: \.self) { model in
                        Label { Text(appState.modelDisplayName(model)) } icon: { appState.provider(for: model).image }
                            .tag(model)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            controlLabel(
                title: appState.modelDisplayName(effectiveModel),
                isAccent: false, provider: appState.provider(for: effectiveModel)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Model: \(appState.modelDisplayName(effectiveModel))")

        if !appState.efforts(for: effectiveModel).isEmpty {
            Menu {
                Section("Effort Picker") {
                    Button {
                        appState.setSessionEffort(nil, in: windowState)
                    } label: {
                        Text("Auto Effort")
                        if windowState.sessionEffort == nil { Image(systemName: "checkmark") }
                    }
                    Divider()
                    ForEach(appState.efforts(for: effectiveModel), id: \.self) { effort in
                        Button {
                            appState.setSessionEffort(effort, in: windowState)
                        } label: {
                            Text(LocalizedStringKey(effortDisplayName(effort)))
                            if windowState.sessionEffort == effort { Image(systemName: "checkmark") }
                        }
                    }
                }
                ClaudeUltracodeToggle(model: effectiveModel)
            } label: {
                controlLabel(
                    title: effortTitle,
                    isAccent: false
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Effort level: \(effortTitle)")
        }
        ModelSpeedPicker(model: effectiveModel, placement: placement)
    }

    @ViewBuilder
    private func controlLabel(title: String, isAccent: Bool, provider: ChatProvider? = nil) -> some View {
        switch placement {
        case .toolbar:
            ToolbarChipLabel(title: title, provider: provider)
        case .composer:
            ComposerControlLabel(title: title, isAccent: isAccent, provider: provider)
        }
    }
}

struct ToolbarChipLabel: View {
    let title: String
    var provider: ChatProvider? = nil

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 5) {
            if let provider { ProviderMark(provider, size: ClaudeTheme.size(13)) }
            Text(LocalizedStringKey(title))
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
        }
        .foregroundStyle(ClaudeTheme.textSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            isHovered ? ClaudeTheme.surfaceTertiary : ClaudeTheme.surfaceSecondary,
            in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
        )
        .overlay(
            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
                .strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 0.5)
        )
        .onHover { isHovered = $0 }
        .pointerCursorOnHover()
        .animation(.easeInOut(duration: 0.15), value: isHovered)
    }
}

struct ComposerControlLabel: View {
    let title: String
    let isAccent: Bool
    var provider: ChatProvider? = nil

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            if let provider { ProviderMark(provider, size: ClaudeTheme.size(15)) }
            Text(LocalizedStringKey(title))
                .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isAccent ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            isHovered ? ClaudeTheme.surfaceSecondary.opacity(0.85) : Color.clear,
            in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
        )
        .contentShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
        .onHover { isHovered = $0 }
        .pointerCursorOnHover()
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

struct ChatDetailModifiers: ViewModifier {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    func body(content: Content) -> some View {
        content
            .overlay {
                if let request = appState.codexRequests.first(where: { $0.window === windowState }) {
                    ZStack {
                        Color.black.opacity(0.4).ignoresSafeArea()
                        CodexRequestView(request: request) { appState.codexRequests.removeAll { $0.id == request.id } }
                            .id(request.id)
                    }
                } else if let request = windowState.pendingPermissions.first {
                    ZStack {
                        Color.black.opacity(0.4).ignoresSafeArea()
                        PermissionModal(request: request)
                            .clipShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge))
                            .shadow(color: ClaudeTheme.shadowColor, radius: 20)
                            .transition(.scale(scale: 0.95).combined(with: .opacity))
                    }
                    .animation(.spring(response: 0.3, dampingFraction: 0.85), value: windowState.pendingPermissions.count)
                }
            }
            .sheet(isPresented: Bindable(windowState).showModelPicker) {
                ModelPickerSheet()
                    .environment(appState)
                    .environment(windowState)
            }
            .sheet(isPresented: Bindable(windowState).showEffortPicker) {
                EffortPickerSheet()
                    .environment(appState)
                    .environment(windowState)
            }
            .sheet(item: Bindable(windowState).interactiveTerminal) { terminal in
                InteractiveTerminalPopup(state: terminal)
            }
    }
}

// MARK: - Model Picker Sheet

struct ModelPickerSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.dismiss) private var dismiss
    @State private var selectedIndex: Int = 0
    @FocusState private var isFocused: Bool

    private var effectiveModel: String { windowState.sessionModel ?? appState.selectedModel }

    var body: some View {
        VStack(spacing: 16) {
            Text("Select Model")
                .font(.headline)
                .foregroundStyle(ClaudeTheme.textPrimary)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(appState.availableModels.indices, id: \.self) { index in
                            let model = appState.availableModels[index]
                            HStack(alignment: .top, spacing: 10) {
                                ProviderMark(appState.provider(for: model), size: ClaudeTheme.size(16))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(appState.modelDisplayName(model))
                                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                                        .foregroundStyle(ClaudeTheme.textPrimary)
                                    let description = appState.modelDescription(model)
                                    if !description.isEmpty {
                                        Text(description)
                                            .font(.system(size: ClaudeTheme.size(11)))
                                            .foregroundStyle(ClaudeTheme.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer()
                                if effectiveModel == model {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(ClaudeTheme.accent)
                                        .padding(.top, 2)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(index == selectedIndex ? ClaudeTheme.accentSubtle : ClaudeTheme.surfacePrimary)
                            .clipShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
                            .onTapGesture {
                                appState.setSessionModel(model, in: windowState)
                                dismiss()
                            }
                        }
                    }
                }
                .onChange(of: selectedIndex) { _, index in proxy.scrollTo(index) }
            }
            .frame(height: 420)

            Text("↑↓ Select  ↵ Confirm  esc Cancel")
                .font(.caption)
                .foregroundStyle(ClaudeTheme.textTertiary)
        }
        .padding(20)
        .frame(width: 380)
        .background(ClaudeTheme.background)
        .focusable()
        .focused($isFocused)
        .onKeyPress(.upArrow) {
            selectedIndex = (selectedIndex - 1 + appState.availableModels.count) % appState.availableModels.count
            return .handled
        }
        .onKeyPress(.downArrow) {
            selectedIndex = (selectedIndex + 1) % appState.availableModels.count
            return .handled
        }
        .onKeyPress(.return) {
            guard appState.availableModels.indices.contains(selectedIndex) else { return .ignored }
            appState.setSessionModel(appState.availableModels[selectedIndex], in: windowState)
            dismiss()
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onAppear {
            selectedIndex = appState.availableModels.firstIndex(of: effectiveModel) ?? 0
            DispatchQueue.main.async { isFocused = true }
        }
        .onChange(of: appState.availableModels) {
            selectedIndex = appState.availableModels.firstIndex(of: effectiveModel) ?? 0
        }
    }
}

// MARK: - Effort Picker Sheet

struct EffortPickerSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.dismiss) private var dismiss
    @State private var selectedIndex: Int = 0
    @FocusState private var isFocused: Bool

    // 0 = Auto (nil), 1...n = availableSessionEfforts
    private var items: [String?] { [nil] + appState.efforts(for: windowState.sessionModel ?? appState.selectedModel).map { Optional($0) } }

    private var effectiveEffort: String? { windowState.sessionEffort }

    var body: some View {
        VStack(spacing: 16) {
            Text("Select Effort Level")
                .font(.headline)
                .foregroundStyle(ClaudeTheme.textPrimary)

            VStack(spacing: 8) {
                ForEach(items.indices, id: \.self) { index in
                    let effort = items[index]
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LocalizedStringKey(effort.map(effortDisplayName) ?? "Auto"))
                                .foregroundStyle(ClaudeTheme.textPrimary)
                            if let model = appState.codexModel(for: windowState.sessionModel ?? appState.selectedModel) {
                                if let effort, let description = model.effortDescriptions[effort] {
                                    Text(LocalizedStringKey(description))
                                        .font(.caption2)
                                        .foregroundStyle(ClaudeTheme.textTertiary)
                                } else if effort == nil, let level = appState.defaultEffort(for: windowState.sessionModel ?? appState.selectedModel) ?? model.defaultEffort {
                                    Text(LocalizedStringKey(effortDisplayName(level)))
                                        .font(.caption2)
                                        .foregroundStyle(ClaudeTheme.textTertiary)
                                }
                            }
                        }
                        Spacer()
                        if effectiveEffort == effort {
                            Image(systemName: "checkmark")
                                .foregroundStyle(ClaudeTheme.accent)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(index == selectedIndex ? ClaudeTheme.accentSubtle : ClaudeTheme.surfacePrimary)
                    .clipShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
                    .onTapGesture {
                        appState.setSessionEffort(effort, in: windowState)
                        dismiss()
                    }
                }
            }

            ClaudeUltracodeToggle(model: windowState.sessionModel ?? appState.selectedModel)
            ModelSpeedPicker(model: windowState.sessionModel ?? appState.selectedModel)

            Text("↑↓ Select  ↵ Confirm  esc Cancel")
                .font(.caption)
                .foregroundStyle(ClaudeTheme.textTertiary)
        }
        .padding(20)
        .frame(width: 300)
        .background(ClaudeTheme.background)
        .focusable()
        .focused($isFocused)
        .onKeyPress(.upArrow) {
            selectedIndex = (selectedIndex - 1 + items.count) % items.count
            return .handled
        }
        .onKeyPress(.downArrow) {
            selectedIndex = (selectedIndex + 1) % items.count
            return .handled
        }
        .onKeyPress(.return) {
            guard items.indices.contains(selectedIndex) else { return .ignored }
            appState.setSessionEffort(items[selectedIndex], in: windowState)
            dismiss()
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onAppear {
            selectedIndex = items.firstIndex(where: { $0 == effectiveEffort }) ?? 0
            DispatchQueue.main.async { isFocused = true }
        }
    }
}

#Preview {
    MainView()
        .environment(AppState())
        .environment(WindowState())
}
