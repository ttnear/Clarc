import SwiftUI
import ClarcCore
import ClarcChatKit

/// Dedicated project window — shares AppState, WindowState.isProjectWindow = true
struct ProjectWindowView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @State private var sidebarTab: MainView.SidebarTab = .history
    @State private var fileSearchTrigger = false
    @State private var inspectorStarted = false
    @State private var terminalSessions = InspectorTerminalSessions()
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        Group {
            if windowState.isInitialized {
                HSplitView {
                    mainSplit

                    if appState.inspectorPosition == .right, inspectorStarted {
                        InspectorPanel(position: .right, sessions: terminalSessions)
                    }
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ClaudeTheme.background)
            }
        }
        .onAppear {
            windowState.isProjectWindow = true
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
        .navigationTitle(windowState.selectedProject?.name ?? "Project")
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
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            // Sidebar tabs (History/Files)
            ClaudeSegmentedControl(selection: $sidebarTab)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            ClaudeThemeDivider()

            switch sidebarTab {
            case .files:
                if let project = windowState.selectedProject {
                    FileTreeView(projectPath: project.path, searchTrigger: $fileSearchTrigger)
                }
            case .history:
                HistoryListView()
            }

            SidebarTabShortcuts(sidebarTab: $sidebarTab, fileSearchTrigger: $fileSearchTrigger, columnVisibility: $columnVisibility)

            ClaudeThemeDivider()

            if let project = windowState.selectedProject {
                GitStatusView(projectPath: project.path)
            }
        }
        .background(ClaudeTheme.sidebarBackground)
        .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 360)
    }

    // MARK: - Detail

    @AppStorage("inspectorBottomHeight") private var bottomInspectorHeight: Double = 280

    private var chatCore: some View {
        VStack(spacing: 0) {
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
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ClaudeTheme.background)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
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
            }
        }
        .focusedValue(\.startNewChat) {
            appState.startNewChat(in: windowState)
        }
    }

}
