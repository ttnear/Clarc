import SwiftUI
import ClarcCore
import ClarcChatKit

// MARK: - FocusedValues

private struct StartNewChatKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var startNewChat: (() -> Void)? {
        get { self[StartNewChatKey.self] }
        set { self[StartNewChatKey.self] = newValue }
    }
}

// MARK: - ProjectWindowValue

struct ProjectWindowValue: Codable, Hashable {
    let projectId: UUID
    let instanceId: UUID
}

// MARK: - App

@main
struct ClarcApp: App {
    @State private var appState = AppState()
    @FocusedValue(\.startNewChat) private var startNewChat
    private let updateService = UpdateService.shared

    var body: some Scene {
        WindowGroup {
            MainWindowRoot(appState: appState)
                .focusable(false)
        }
        .defaultSize(width: 1000, height: 700)
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Chat") {
                    startNewChat?()
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") {
                    updateService.checkForUpdates()
                }
            }
            CommandMenu("Theme") {
                ForEach(AppTheme.allCases) { theme in
                    Button(theme.displayName) {
                        appState.selectedTheme = theme
                    }
                    .disabled(appState.selectedTheme == theme)
                }
            }
        }

        // Dedicated project window — opened on double-click
        WindowGroup(id: "project-window", for: ProjectWindowValue.self) { $value in
            if let id = value?.projectId {
                ProjectWindowRoot(appState: appState, projectId: id)
                    .focusable(false)
            }
        }
        .defaultSize(width: 1000, height: 700)

        Settings {
            SettingsWindowRoot(appState: appState)
        }
    }
}

enum ClarcLink {
    static func destination(for url: URL) -> URL? {
        guard url.scheme == nil else { return url }
        if url.host == nil, url.path.hasPrefix("/") {
            return URL(fileURLWithPath: url.path)
        }
        let prefix = url.host == nil ? "https://" : "https:"
        return URL(string: prefix + url.absoluteString)
    }

    @MainActor
    static let action = OpenURLAction { url in
        guard let target = destination(for: url) else { return .discarded }
        guard target.isFileURL else { return .systemAction(target) }
        guard FileManager.default.fileExists(atPath: target.path) else {
            NSSound.beep()
            return .discarded
        }
        let imageExtensions = ["png", "jpg", "jpeg", "gif", "tif", "tiff", "heic", "webp", "bmp"]
        if imageExtensions.contains(target.pathExtension.lowercased()),
           let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") {
            NSWorkspace.shared.open([target], withApplicationAt: preview, configuration: .init()) { _, error in
                if error != nil { NSWorkspace.shared.activateFileViewerSelecting([target]) }
            }
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([target])
        }
        return .handled
    }
}

// MARK: - Main Window Root

struct MainWindowRoot: View {
    let appState: AppState
    @State private var windowState = WindowState()
    @State private var chatBridge = ChatBridge()

    var body: some View {
        MainView()
            .environment(appState)
            .environment(windowState)
            .environment(chatBridge)
            .environment(\.openURL, ClarcLink.action)
            .task { await appState.observePermissions(in: windowState) }
            .task {
                await appState.initialize()
                appState.setupChatBridge(chatBridge, for: windowState)
                await appState.initializeWindow(windowState)
                await NotificationService.shared.requestAuthorizationIfNeeded()
                NotificationService.shared.onNotificationTapped = { projectId, sessionId in
                    appState.handleNotificationTap(projectId: projectId, sessionId: sessionId, mainWindow: windowState)
                }
            }
    }
}

// MARK: - Settings Window Root

struct SettingsWindowRoot: View {
    let appState: AppState
    @State private var windowState = WindowState()

    var body: some View {
        SettingsView()
            .environment(appState)
            .environment(windowState)
    }
}

// MARK: - Project Window Root

struct ProjectWindowRoot: View {
    let appState: AppState
    let projectId: UUID
    @State private var windowState = WindowState()
    @State private var chatBridge = ChatBridge()

    var body: some View {
        ProjectWindowView()
            .environment(appState)
            .environment(windowState)
            .environment(chatBridge)
            .environment(\.openURL, ClarcLink.action)
            .task { await appState.observePermissions(in: windowState) }
            .task {
                // AppState is already initialized at this point
                appState.setupChatBridge(chatBridge, for: windowState)
                await appState.initializeWindow(windowState, selectingProjectId: projectId)
                // Apply pending notification navigation (new window case)
                if let sessionId = appState.pendingNotificationSession.removeValue(forKey: projectId) {
                    appState.selectSession(id: sessionId, in: windowState)
                }
            }
            .onAppear { appState.registerOpenProjectWindow(projectId) }
            .onDisappear { appState.unregisterOpenProjectWindow(projectId) }
            // Apply pending notification navigation (already-open window case)
            .onChange(of: appState.pendingNotificationSession[projectId]) { _, sessionId in
                guard windowState.isInitialized, let sessionId else { return }
                appState.selectSession(id: sessionId, in: windowState)
                appState.pendingNotificationSession.removeValue(forKey: projectId)
            }
    }
}
