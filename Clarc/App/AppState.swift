import Foundation
import ClarcCore
import SwiftUI
import os
import ClarcChatKit

// MARK: - Per-Session Stream State

/// Cache key for reloadCommittedFromDisk: both size and mtime must match to skip a parse.
/// Using size alone misses shrink/rewrite (e.g. `claude --resume` compaction).
nonisolated private struct ReloadCacheKey: Equatable {
    let size: UInt64
    let mtime: Date
}

/// Encapsulates all independent state per session.
/// Stored in the `AppState.sessionStates` dictionary keyed by session ID.
struct SessionStreamState {
    // Two-tier message storage: disk truth + live tail
    var committedMessages: [ChatMessage] = []
    var streamingTail: StreamingTail?

    /// UI-only messages that are never written to jsonl (errors,
    /// terminal transcript). Survives disk reloads — disk only owns committedMessages.
    var localAddendum: [ChatMessage] = []

    /// The full message list for rendering and saving.
    var allMessages: [ChatMessage] {
        committedMessages + (streamingTail?.messages ?? []) + localAddendum
    }

    mutating func recordCompaction() {
        let index = committedMessages.lastIndex { $0.role == .user } ?? committedMessages.endIndex
        guard index == 0 || !committedMessages[index - 1].isCompactBoundary else { return }
        committedMessages.insert(ChatMessage(role: .assistant, content: "Previous conversation has been compacted",
                                             isCompactBoundary: true), at: index)
    }

    // Streaming lifecycle
    var isStreaming = false
    var isThinking = false
    var activeStreamId: UUID?
    var streamingStartDate: Date?
    var streamTask: Task<Void, Never>?
    var flushTask: Task<Void, Never>?

    // Per-session overrides (persisted in memory across session switches)
    var model: String?
    var effort: String?
    var permissionMode: PermissionMode?

    // Session statistics
    var costUsd: Double = 0
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cacheCreationTokens: Int = 0
    var cacheReadTokens: Int = 0
    var durationMs: Double = 0
    var turns: Int = 0
    var lastTurnContextUsedPercentage: Double?
    var activeModelName: String?
}

/// Holds the in-flight messages and delta buffers for the currently active streaming turn.
/// Created when streaming starts; discarded after the turn ends and disk is reloaded.
struct StreamingTail {
    var provider: ChatProvider?
    var messages: [ChatMessage] = []
    var textDeltaBuffer: String = ""
    var receivedClaudeTextDelta = false
    var codexTurnStarted = false
    var lastCodexTextItemID: String?
    var pendingToolResults: [(toolUseId: String, content: String, isError: Bool)] = []
    var needsNewMessage: Bool = false
    var activeToolId: String?
    var activeToolInputBuffer: String = ""
    var activeThinkingId: String?
    var thinkingDeltaBuffer: String = ""
    var thinkingStartDate: Date?
}

@Observable
@MainActor
final class AppState {

    // MARK: - Logger

    private let logger = Logger(subsystem: "com.claudework", category: "AppState")

    // MARK: - Projects (shared)

    var projects: [Project] = []

    // MARK: - Per-Session State (shared — managed independently by session ID regardless of window)

    /// Independent state for all active sessions. Key: sessionId
    /// `internal` (not private) — read access required from WindowState / extensions
    var sessionStates: [String: SessionStreamState] = [:]

    @ObservationIgnored private var pendingHistoryContext = Set<String>()
    private let chatWindows = NSHashTable<WindowState>.weakObjects()

    /// Last (size, mtime) seen by reloadCommittedFromDisk. Skips parse only when
    /// both attributes match, so shrink/rewrite always triggers a fresh parse.
    private var lastCommittedReloadKey: [String: ReloadCacheKey] = [:]

    /// Retained token for the NSApplication.didBecomeActiveNotification observer.
    /// Stored so we can remove it in deinit.
    private var didBecomeActiveObserverToken: NSObjectProtocol?

    // MARK: - Session Summaries (shared — lightweight metadata for all projects)

    var allSessionSummaries: [ChatSession.Summary] = []

    // MARK: - Theme

    var selectedTheme: AppTheme = AppTheme(rawValue: UserDefaults.standard.string(forKey: "selectedTheme") ?? "") ?? .monochrome {
        didSet {
            UserDefaults.standard.set(selectedTheme.rawValue, forKey: "selectedTheme")
            ThemeStore.shared.current = selectedTheme
            themeRevision += 1
        }
    }
    /// Incrementing causes NavigationSplitView to rebuild and immediately apply theme colors
    var themeRevision: Int = 0

    // MARK: - Font Size

    var fontSizeAdjustment: Int = (UserDefaults.standard.object(forKey: "fontSizeAdjustment") as? Int) ?? 0 {
        didSet {
            UserDefaults.standard.set(fontSizeAdjustment, forKey: "fontSizeAdjustment")
            ThemeStore.shared.fontSizeAdjustment = fontSizeAdjustment
            themeRevision += 1
        }
    }

    func increaseFontSize() {
        guard fontSizeAdjustment < ThemeStore.maxFontSizeAdjustment else { return }
        fontSizeAdjustment += 1
    }

    func decreaseFontSize() {
        guard fontSizeAdjustment > ThemeStore.minFontSizeAdjustment else { return }
        fontSizeAdjustment -= 1
    }

    var messageFontSizeAdjustment: Int = (UserDefaults.standard.object(forKey: "messageFontSizeAdjustment") as? Int) ?? 0 {
        didSet {
            UserDefaults.standard.set(messageFontSizeAdjustment, forKey: "messageFontSizeAdjustment")
            ThemeStore.shared.messageFontSizeAdjustment = messageFontSizeAdjustment
            themeRevision += 1
        }
    }

    func increaseMessageFontSize() {
        guard messageFontSizeAdjustment < ThemeStore.maxFontSizeAdjustment else { return }
        messageFontSizeAdjustment += 1
    }

    func decreaseMessageFontSize() {
        guard messageFontSizeAdjustment > ThemeStore.minFontSizeAdjustment else { return }
        messageFontSizeAdjustment -= 1
    }

    // MARK: - Model

    let codex = CodexService()
    var codexRequests: [CodexRequest] = []
    var codexInstalled = false
    var codexCatalog: [CodexService.Model] = []
    var codexModels: [String] { codexCatalog.map { CodexService.prefix + $0.id } }
    func efforts(for model: String) -> [String] {
        if model.hasPrefix(CodexService.prefix) { return codexModel(for: model)?.efforts ?? [] }
        guard let entry = claudeModel(for: model), entry.supportsEffort != false else { return [] }
        return entry.supportedEffortLevels ?? []
    }

    func claudeModel(for model: String) -> ClaudeService.Model? {
        if let exact = claudeCatalog.first(where: { $0.value == model || $0.resolvedModel == model }) { return exact }
        // Older preferences may store the family alias without a context-window suffix.
        let family = model.replacingOccurrences(of: "[1m]", with: "")
        guard ["opus", "sonnet", "haiku", "fable"].contains(family) else { return nil }
        return claudeCatalog.first {
            $0.value != "default" && ($0.value == family + "[1m]" || $0.resolvedModel?.hasPrefix("claude-" + family + "-") == true)
        }
    }

    private var claudeFastModels = UserDefaults.standard.stringArray(forKey: "claudeFastModels") ?? [] {
        didSet { UserDefaults.standard.set(claudeFastModels, forKey: "claudeFastModels") }
    }

    func claudeFastMode(for model: String) -> Bool? {
        guard let entry = claudeModel(for: model), entry.supportsFastMode == true else { return nil }
        return claudeFastModels.contains(entry.resolvedModel ?? entry.value)
    }

    func setClaudeFastMode(_ enabled: Bool, for model: String) {
        guard let entry = claudeModel(for: model), entry.supportsFastMode == true else { return }
        let key = entry.resolvedModel ?? entry.value
        claudeFastModels.removeAll { $0 == key }
        if enabled { claudeFastModels.append(key) }
    }

    func supportsUltracode(for model: String) -> Bool {
        !model.hasPrefix(CodexService.prefix) && efforts(for: model).contains("xhigh")
    }

    func validatedEffort(_ effort: String?, for model: String) -> String? {
        guard let effort else { return nil }
        if effort == "ultracode", supportsUltracode(for: model) { return effort }
        return efforts(for: model).contains(effort) ? effort : nil
    }

    func codexModel(for model: String) -> CodexService.Model? {
        codexCatalog.first { CodexService.prefix + $0.id == model || (model == CodexService.defaultModel && $0.isDefault) }
    }

    private var codexSpeeds = UserDefaults.standard.dictionary(forKey: "codexModelSpeeds") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(codexSpeeds, forKey: "codexModelSpeeds") }
    }

    func speed(for model: String) -> String? {
        guard let entry = codexModel(for: model), let tier = codexSpeeds[entry.id],
              tier == "default" || entry.serviceTiers.contains(where: { $0.id == tier }) else { return nil }
        return tier
    }

    func setSpeed(_ tier: String?, for model: String) {
        guard let entry = codexModel(for: model) else { return }
        codexSpeeds[entry.id] = tier
    }

    func defaultEffort(for model: String) -> String? {
        let preference = model.hasPrefix(CodexService.prefix) ? codexEffort : selectedEffort
        return efforts(for: model).contains(preference) ? preference : nil
    }
    var claudeCatalog: [ClaudeService.Model] = []
    private static let fallbackClaudeModels = ["default", "best", "fable", "opus", "opus[1m]", "opusplan", "sonnet", "sonnet[1m]", "haiku"]

    var availableModels: [String] {
        let claudeModels = claudeCatalog.isEmpty ? Self.fallbackClaudeModels : claudeCatalog.map(\.value)
        return claudeModels + (codexInstalled ? [CodexService.defaultModel] + codexModels : [])
    }

    func provider(for model: String) -> ChatProvider {
        ChatProvider(usesCodex: model.hasPrefix(CodexService.prefix))
    }

    func modelDisplayName(_ model: String) -> String {
        if let name = claudeCatalog.first(where: { $0.value == model })?.displayName, !name.isEmpty { return name }
        if model.hasPrefix(CodexService.prefix) {
            if model == CodexService.defaultModel { return "Codex (Default)" }
            return model.dropFirst(CodexService.prefix.count).uppercased()
        }
        switch model {
        case "default": return "Default"
        case "best": return "Best"
        case "fable": return "Fable"
        case "opus": return "Opus"
        case "opus[1m]": return "Opus 1M"
        case "opusplan": return "Opus Plan"
        case "sonnet": return "Sonnet"
        case "sonnet[1m]": return "Sonnet 1M"
        case "haiku": return "Haiku"
        default: return model.capitalized
        }
    }

    func modelDescription(_ model: String) -> String {
        if let description = claudeCatalog.first(where: { $0.value == model })?.description { return description }
        let key: String
        switch model {
        case "default":   key = "model.desc.default"
        case "best":      key = "model.desc.best"
        case "fable":     key = "model.desc.fable"
        case "opus":      key = "model.desc.opus"
        case "opus[1m]":  key = "model.desc.opus1m"
        case "opusplan":  key = "model.desc.opusplan"
        case "sonnet":    key = "model.desc.sonnet"
        case "sonnet[1m]": key = "model.desc.sonnet1m"
        case "haiku":     key = "model.desc.haiku"
        default: return ""
        }
        return NSLocalizedString(key, comment: "")
    }
    static func permissionModeDescription(_ mode: PermissionMode) -> String {
        let key: String
        switch mode {
        case .default:           key = "perm.desc.default"
        case .acceptEdits:       key = "perm.desc.acceptEdits"
        case .plan:              key = "perm.desc.plan"
        case .auto:              key = "perm.desc.auto"
        case .bypassPermissions: key = "perm.desc.bypassPermissions"
        }
        return NSLocalizedString(key, comment: "")
    }

    static func effortDescription(_ effort: String) -> String {
        let key: String
        switch effort {
        case "auto":   key = "effort.desc.auto"
        case "low":    key = "effort.desc.low"
        case "medium": key = "effort.desc.medium"
        case "high":   key = "effort.desc.high"
        case "xhigh":  key = "effort.desc.xhigh"
        case "max":    key = "effort.desc.max"
        default: return ""
        }
        return NSLocalizedString(key, comment: "")
    }

    var selectedModel: String = UserDefaults.standard.string(forKey: "selectedModel") ?? "opus" {
        didSet { UserDefaults.standard.set(selectedModel, forKey: "selectedModel") }
    }

    var selectedEffort: String = UserDefaults.standard.string(forKey: "selectedEffort") ?? "auto" {
        didSet { UserDefaults.standard.set(selectedEffort, forKey: "selectedEffort") }
    }

    var codexEffort: String = UserDefaults.standard.string(forKey: "codexEffort")
        ?? UserDefaults.standard.string(forKey: "selectedEffort") ?? "auto" {
        didSet { UserDefaults.standard.set(codexEffort, forKey: "codexEffort") }
    }

    // MARK: - Notifications

    var notificationsEnabled: Bool = (UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(notificationsEnabled, forKey: "notificationsEnabled") }
    }

    // MARK: - Focus Mode

    var focusMode: Bool = (UserDefaults.standard.object(forKey: "focusMode") as? Bool) ?? false {
        didSet { UserDefaults.standard.set(focusMode, forKey: "focusMode") }
    }

    // MARK: - Inspector Layout

    /// Where the memo / terminal inspector panel is docked. Defaults to the right side.
    var inspectorPosition: InspectorPosition = InspectorPosition(rawValue: UserDefaults.standard.string(forKey: "inspectorPosition") ?? "") ?? .right {
        didSet { UserDefaults.standard.set(inspectorPosition.rawValue, forKey: "inspectorPosition") }
    }

    /// When true, memo and terminal are shown together (split) instead of one tab at a time.
    var inspectorShowBoth: Bool = (UserDefaults.standard.object(forKey: "inspectorShowBoth") as? Bool) ?? false {
        didSet { UserDefaults.standard.set(inspectorShowBoth, forKey: "inspectorShowBoth") }
    }

    // MARK: - Attachment Auto-Preview Settings

    private static let autoPreviewSettingsKey = "attachmentAutoPreviewSettings"

    var autoPreviewSettings: AttachmentAutoPreviewSettings = {
        guard let data = UserDefaults.standard.data(forKey: AppState.autoPreviewSettingsKey),
              let settings = try? JSONDecoder().decode(AttachmentAutoPreviewSettings.self, from: data) else {
            return AttachmentAutoPreviewSettings()
        }
        return settings
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(autoPreviewSettings) {
                UserDefaults.standard.set(data, forKey: AppState.autoPreviewSettingsKey)
            }
        }
    }

    /// Pending session to navigate to when a project window opens or is already open.
    /// Keyed by projectId; consumed once applied.
    var pendingNotificationSession: [UUID: String] = [:]

    /// Ref-counted set of projectIds with at least one open dedicated project window.
    /// Used to decide whether a notification tap should route to the main window or
    /// hand off to an existing project window via `pendingNotificationSession`.
    @ObservationIgnored
    var openProjectWindowCounts: [UUID: Int] = [:]

    func registerOpenProjectWindow(_ projectId: UUID) {
        openProjectWindowCounts[projectId, default: 0] += 1
    }

    func unregisterOpenProjectWindow(_ projectId: UUID) {
        guard let count = openProjectWindowCounts[projectId] else { return }
        if count <= 1 {
            openProjectWindowCounts.removeValue(forKey: projectId)
        } else {
            openProjectWindowCounts[projectId] = count - 1
        }
    }

    func hasOpenProjectWindow(for projectId: UUID) -> Bool {
        (openProjectWindowCounts[projectId] ?? 0) > 0
    }

    /// Routes a notification tap to the right window without spawning a new one.
    /// Hands off to an existing project window if one is open for that project;
    /// otherwise navigates the supplied main window in place.
    func handleNotificationTap(projectId: UUID, sessionId: String, mainWindow: WindowState) {
        if hasOpenProjectWindow(for: projectId) {
            pendingNotificationSession[projectId] = sessionId
            return
        }
        selectSession(id: sessionId, in: mainWindow)
    }

    /// Sets the model for the current session and persists it in the session state.
    func setSessionModel(_ model: String, in window: WindowState) {
        if let project = window.selectedProject { UserDefaults.standard.set(model, forKey: "projectModel-" + project.id.uuidString) }
        if let effort = window.sessionEffort, validatedEffort(effort, for: model) == nil { window.sessionEffort = nil }
        window.sessionModel = model
        let key = window.currentSessionId ?? window.newSessionKey
        updateState(key) { state in
            state.model = model
            state.effort = window.sessionEffort
            // Drop the cached CLI-reported name so the status line reflects the
            // user's choice immediately; the next system event will refill it.
            state.activeModelName = nil
        }
    }

    /// Sets the effort for the current session and persists it in the session state.
    func setSessionEffort(_ effort: String?, in window: WindowState) {
        window.sessionEffort = effort
        let key = window.currentSessionId ?? window.newSessionKey
        updateState(key) { $0.effort = effort }
    }

    /// Sets the permission mode for the current session and persists it in the session state.
    func setSessionPermissionMode(_ mode: PermissionMode, in window: WindowState) {
        window.sessionPermissionMode = mode
        let key = window.currentSessionId ?? window.newSessionKey
        updateState(key) { $0.permissionMode = mode }
    }

    func modelDisplayName(for model: String, in window: WindowState) -> String {
        if let active = activeModelName(in: window) {
            return active
        }
        return modelDisplayName(model)
    }

    static func formatModelId(_ raw: String) -> String {
        let lower = raw.lowercased()
        let family: String
        if lower.contains("fable") { family = "Fable" }
        else if lower.contains("opus") { family = "Opus" }
        else if lower.contains("sonnet") { family = "Sonnet" }
        else if lower.contains("haiku") { family = "Haiku" }
        else { return raw }

        let parts = lower.components(separatedBy: CharacterSet(charactersIn: "-"))
        if let idx = parts.firstIndex(where: { $0 == family.lowercased() }),
           idx + 1 < parts.count {
            let ver = parts[(idx + 1)...].prefix(2).filter { $0.allSatisfy(\.isNumber) }
            if !ver.isEmpty { return "\(family) \(ver.joined(separator: "."))" }
        }
        return family
    }

    // MARK: - Permissions

    var permissionMode: PermissionMode = .default {
        didSet { UserDefaults.standard.set(permissionMode.rawValue, forKey: "selectedPermissionMode") }
    }

    var codexPermissionMode = PermissionMode(rawValue: UserDefaults.standard.string(forKey: "codexPermissionMode") ?? "") ?? .default {
        didSet { UserDefaults.standard.set(codexPermissionMode.rawValue, forKey: "codexPermissionMode") }
    }

    func defaultPermissionMode(for model: String) -> PermissionMode {
        model.hasPrefix(CodexService.prefix) ? codexPermissionMode : permissionMode
    }

    // MARK: - GitHub

    var isLoggedIn = false
    var gitHubUser: GitHubUser?
    var repos: [GitHubRepo] = []

    // MARK: - CLI Version

    var claudeVersion: String?
    var codexVersion: String?
    var busyCLIProviders: Set<ChatProvider> = []
    var cliMaintenanceMessages: [ChatProvider: String] = [:]

    func checkCLIVersion(for provider: ChatProvider, update: Bool = false) async {
        guard busyCLIProviders.insert(provider).inserted else { return }
        defer { busyCLIProviders.remove(provider) }
        cliMaintenanceMessages[provider] = nil
        do {
            switch provider {
            case .claude:
                claudeVersion = try await claude.checkVersion(update: update)
            case .openAI:
                let path = await claude.resolvedShellPath()
                if update { try await codex.updateCLI(path: path) }
                codexVersion = try await codex.installedVersion(path: path)
            }
            if update { cliMaintenanceMessages[provider] = String(localized: "Update check complete.") }
        } catch {
            cliMaintenanceMessages[provider] = error.localizedDescription
        }
    }

    // MARK: - Onboarding

    var claudeInstalled = false
    var onboardingCompleted = UserDefaults.standard.bool(forKey: "onboardingCompleted")

    // MARK: - Services

    let github = GitHubService()
    let permission = PermissionServer()
    let metaStore = SessionMetaStore()
    let cliStore: CLISessionStore
    let claude: ClaudeService
    let persistence: PersistenceService
    let directoryWatcher = DirectoryWatcher()

    init(cliDirectory: URL? = nil, claudeProjectDirectory: URL? = nil) {
        let metaStore = self.metaStore
        let cliStore = CLISessionStore(metaStore: metaStore, projectDirectory: claudeProjectDirectory)
        self.cliStore = cliStore
        self.claude = ClaudeService(cliStore: cliStore, cliDirectory: cliDirectory)
        self.persistence = PersistenceService(metaStore: metaStore, cliStore: cliStore)

        self.didBecomeActiveObserverToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Build project lookup once instead of nested first(where:) per session
                let projectLookup = Dictionary(uniqueKeysWithValues: self.projects.map { ($0.id, $0.path) })
                for (sid, state) in self.sessionStates where !state.isStreaming {
                    guard let summary = self.allSessionSummaries.first(where: { $0.id == sid }),
                          let cwd = projectLookup[summary.projectId] else { continue }
                    self.reloadCommittedFromDisk(sessionId: sid, projectId: summary.projectId, cwd: cwd)
                }
            }
        }
    }

    isolated deinit {
        if let token = didBecomeActiveObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Private State

    // MARK: - Window-Scoped Session State Accessors

    func streamState(in window: WindowState) -> SessionStreamState {
        sessionStates[window.currentSessionId ?? window.newSessionKey] ?? SessionStreamState()
    }

    func messages(in window: WindowState) -> [ChatMessage] {
        streamState(in: window).allMessages
    }

    func isStreaming(in window: WindowState) -> Bool {
        streamState(in: window).isStreaming
    }

    /// Whether the stream identified by `key` owns the foreground window — i.e. the
    /// user is currently viewing that session. A stream detached to the background
    /// (the user switched projects or started a new chat, clearing currentSessionId)
    /// does NOT own the foreground and must not mutate `window` state.
    func isForegroundStream(_ key: String, in window: WindowState) -> Bool {
        window.currentSessionId == key
    }

    func isThinking(in window: WindowState) -> Bool {
        streamState(in: window).isThinking
    }

    func streamingStartDate(in window: WindowState) -> Date? {
        streamState(in: window).streamingStartDate
    }

    func activeModelName(in window: WindowState) -> String? {
        streamState(in: window).activeModelName
    }

    func lastTurnContextUsedPercentage(in window: WindowState) -> Double? {
        streamState(in: window).lastTurnContextUsedPercentage
    }

    func sessionCostUsd(in window: WindowState) -> Double {
        streamState(in: window).costUsd
    }

    func sessionTurns(in window: WindowState) -> Int {
        streamState(in: window).turns
    }

    func sessionInputTokens(in window: WindowState) -> Int {
        streamState(in: window).inputTokens
    }

    func sessionOutputTokens(in window: WindowState) -> Int {
        streamState(in: window).outputTokens
    }

    func sessionCacheCreationTokens(in window: WindowState) -> Int {
        streamState(in: window).cacheCreationTokens
    }

    func sessionCacheReadTokens(in window: WindowState) -> Int {
        streamState(in: window).cacheReadTokens
    }

    func sessionDurationMs(in window: WindowState) -> Double {
        streamState(in: window).durationMs
    }

    func currentSession(in window: WindowState) -> ChatSession? {
        guard let id = window.currentSessionId else { return nil }
        guard let summary = allSessionSummaries.first(where: { $0.id == id }) else { return nil }
        return summary.makeSession()
    }

    /// Check whether a given session is streaming in the background (not foreground) of this window
    func isBackgroundStreaming(_ sessionId: String, in window: WindowState) -> Bool {
        guard sessionId != (window.currentSessionId ?? window.newSessionKey) else { return false }
        return sessionStates[sessionId]?.isStreaming ?? false
    }

    /// Returns the set of session IDs currently streaming in the background of this window.
    func backgroundStreamingSessionIds(in window: WindowState) -> Set<String> {
        let currentKey = window.currentSessionId ?? window.newSessionKey
        return Set(sessionStates.compactMap { key, state in
            (state.isStreaming && key != currentKey) ? key : nil
        })
    }

    // MARK: - Initialization

    func loadClaudeModels(binary: String) async {
        do {
            let models = try await claude.models(binary: binary)
            if !models.isEmpty { claudeCatalog = models }
        } catch {
            logger.warning("Failed to fetch Claude CLI models: \(error.localizedDescription)")
        }
    }

    /// Once per app launch — start services and load shared data
    func initialize() async {
        ThemeStore.shared.current = selectedTheme
        ThemeStore.shared.fontSizeAdjustment = fontSizeAdjustment
        ThemeStore.shared.messageFontSizeAdjustment = messageFontSizeAdjustment

        let binary = await claude.findClaudeBinary()
        claudeInstalled = binary != nil

        if let binary {
            Task { await loadClaudeModels(binary: binary) }
            do {
                claudeVersion = try await claude.checkVersion()
            } catch {
                logger.warning("Failed to fetch Claude CLI version: \(error.localizedDescription)")
            }
        }

        projects = await persistence.loadProjects()
        var seenPaths = Set<String>()
        let deduplicated = projects.filter { seenPaths.insert($0.path).inserted }
        if deduplicated.count != projects.count {
            projects = deduplicated
            try? await persistence.saveProjects(projects)
        }

        if let cachedUser = await persistence.loadGitHubUser() {
            gitHubUser = cachedUser
            isLoggedIn = true
            _ = await github.loadToken()
        }

        // Load all session summaries (excluding message bodies). Merges
        // CLI-backed sessions (~/.claude/projects/...) with the legacy
        // Clarc-owned JSON store, preferring CLI-backed when both exist for
        // the same session id.
        allSessionSummaries = await mergedSummariesAcrossProjects()

        for project in projects {
            watchProjectDirectory(project)
        }

        let path = await claude.resolvedShellPath()
        let hasCodex = path.split(separator: ":").contains {
            FileManager.default.isExecutableFile(atPath: String($0) + "/codex")
        }
        codexInstalled = hasCodex
        if hasCodex {
            if !claudeInstalled && UserDefaults.standard.string(forKey: "selectedModel") == nil {
                selectedModel = CodexService.defaultModel
            }
            Task {
                codexCatalog = (try? await codex.models(path: path)) ?? []
            }
        }
        if (claudeInstalled || hasCodex) && !onboardingCompleted {
            onboardingCompleted = true
            UserDefaults.standard.set(true, forKey: "onboardingCompleted")
        }

        permissionMode = Self.readPermissionModeFromSettings()

        do {
            try await permission.start()
        } catch {
            logger.error("Failed to start permission server: \(error.localizedDescription)")
        }

        // Permission request routing is handled per-window in initializeWindow's listener.

        // Migrate legacy Clarc JSON sessions to CLI-compatible jsonl so they can
        // be resumed with `claude --resume`. Runs in the background; already-migrated
        // sessions (.json.migrated suffix) are skipped automatically.
        let legacySummaries = allSessionSummaries.filter { $0.origin == .legacyClarc }
        Task.detached(priority: .background) { [weak self] in
            guard let self else { return }
            await self.migrateLegacySessions(legacySummaries)
        }
    }

    /// Per-window initialization — restore selected project and load session history
    func initializeWindow(_ window: WindowState, selectingProjectId: UUID? = nil) async {
        // Install the AskUserQuestion answer handler. When the user taps an option in the
        // chat UI, this closure delivers the response to the currently streaming CLI.
        window.answerQuestionHandler = { [weak self, weak window] toolUseId, answers in
            guard let self, let window else { return false }
            return await self.respondToAskUserQuestion(toolUseId: toolUseId, answers: answers, in: window)
        }

        if let projectId = selectingProjectId,
           let project = projects.first(where: { $0.id == projectId }) {
            selectProject(project, in: window)
        } else if let savedId = UserDefaults.standard.string(forKey: "selectedProjectId"),
                  let uuid = UUID(uuidString: savedId),
                  let project = projects.first(where: { $0.id == uuid }) {
            selectProject(project, in: window)
        } else if let first = projects.first {
            selectProject(first, in: window)
        }

        window.isInitialized = true
    }

    func observePermissions(in window: WindowState) async {
        let (token, stream) = await permission.subscribe()
        for await request in stream {
            guard !Task.isCancelled else { break }
            if !window.pendingPermissions.contains(where: { $0.id == request.id }) {
                window.pendingPermissions.append(request)
            }
        }
        await permission.unsubscribe(token: token)
    }

    // MARK: - ChatBridge Setup

    /// Configures a `ChatBridge`'s action handlers and starts an observation loop that keeps
    /// the bridge's state properties in sync with the underlying `sessionStates`.
    func setupChatBridge(_ bridge: ChatBridge, for window: WindowState) {
        bridge.sendHandler = { [weak self, weak window] queued in
            guard let self, let window else { return }
            await self.send(queued, in: window)
        }
        bridge.sendQueuedNowHandler = { [weak self, weak window] id in
            guard let self, let window else { return }
            await self.sendQueuedNow(id, in: window)
        }
        bridge.cancelStreamingHandler = { [weak self, weak window] in
            guard let self, let window else { return }
            await self.cancelStreaming(in: window)
        }
        bridge.sendSlashCommandHandler = { [weak self, weak window] command in
            guard let self, let window else { return }
            await self.sendSlashCommand(command, in: window)
        }
        bridge.runTerminalCommandHandler = { [weak self, weak window] command in
            guard let self, let window else { return }
            await self.runTerminalCommand(command, in: window)
        }
        bridge.editAndResendHandler = { [weak self, weak window] messageId, newContent in
            guard let self, let window else { return }
            await self.editAndResend(messageId: messageId, newContent: newContent, in: window)
        }
        bridge.forkFromHereHandler = { [weak self, weak window] messageId in
            guard let self, let window else { return }
            await self.forkFromHere(messageId: messageId, in: window)
        }
        bridge.fetchRateLimitHandler = { [weak self, weak window] in
            guard let self, let window else { return nil }
            if (window.sessionModel ?? self.selectedModel).hasPrefix(CodexService.prefix) {
                return try? await self.codex.rateLimits(path: self.claude.resolvedShellPath())
            }
            return await RateLimitService.shared.fetchUsage()
        }

        observeStream(bridge, for: window)
        observeSettings(bridge)
    }

    private func observeStream(_ bridge: ChatBridge, for window: WindowState) {
        withObservationTracking {
            let state = streamState(in: window)
            bridge.sessionKey = window.currentSessionId ?? window.newSessionKey
            bridge.messages = state.allMessages
            let questions = state.isStreaming ? state.streamingTail?.messages.flatMap { message in
                message.blocks.compactMap(\.toolCall).filter { $0.name == "AskUserQuestion" && $0.result == nil && !$0.isError }
            } ?? [] : []
            bridge.pendingQuestions = questions
            bridge.isStreaming = state.isStreaming
            bridge.canSendQueuedNow = !state.isStreaming || state.streamingTail?.provider == .claude || state.streamingTail?.codexTurnStarted == true
            bridge.sendingQueuedStopsResponse = state.isStreaming && state.streamingTail?.provider == .claude
            bridge.isThinking = state.isThinking
            bridge.streamingStartDate = state.streamingStartDate
            bridge.lastTurnContextUsedPercentage = state.lastTurnContextUsedPercentage
            bridge.usesCodex = (window.sessionModel ?? selectedModel).hasPrefix(CodexService.prefix)
            bridge.modelDisplayName = modelDisplayName(for: window.sessionModel ?? selectedModel, in: window)
            bridge.sessionStats = ChatSessionStats(
                costUsd: state.costUsd,
                inputTokens: state.inputTokens,
                outputTokens: state.outputTokens,
                cacheCreationTokens: state.cacheCreationTokens,
                cacheReadTokens: state.cacheReadTokens,
                durationMs: state.durationMs,
                turns: state.turns
            )
        } onChange: { [weak self, weak bridge, weak window] in
            Task { @MainActor in
                guard let self, let bridge, let window else { return }
                self.observeStream(bridge, for: window)
            }
        }
    }

    private func observeSettings(_ bridge: ChatBridge) {
        withObservationTracking {
            bridge.autoPreviewSettings = autoPreviewSettings
        } onChange: { [weak self, weak bridge] in
            Task { @MainActor in
                guard let self, let bridge else { return }
                self.observeSettings(bridge)
            }
        }
    }

    // MARK: - Edit & Resend

    func editAndResend(messageId: UUID, newContent: String, in window: WindowState) async {
        let key = window.currentSessionId ?? window.newSessionKey
        var snapshot = sessionStates[key]?.allMessages ?? []
        guard let index = snapshot.firstIndex(where: { $0.id == messageId }),
              snapshot[index].role == .user else { return }

        let trimmed = newContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isStreaming(in: window) {
            await cancelStreaming(in: window)
        }

        snapshot.removeSubrange((index + 1)...)
        snapshot[index].content = trimmed

        window.currentSessionId = nil
        sessionStates.removeValue(forKey: window.newSessionKey)
        lastCommittedReloadKey.removeValue(forKey: window.newSessionKey)
        if index > 0, allSessionSummaries.first(where: { $0.id == key })?.origin == .mixed {
            window.currentSessionId = key
            guard await forkMixed(snapshot: Array(snapshot[..<index]), from: key, in: window) else { return }
        } else if (window.sessionModel ?? selectedModel).hasPrefix(CodexService.prefix), index > 0 {
            window.currentSessionId = key
            guard await forkCodex(snapshot: Array(snapshot[..<index]), sessionID: key, in: window) else { return }
        }
        await sendPrompt(trimmed, skipAppendingUserMessage: true, initialMessages: snapshot, in: window)
    }

    // MARK: - Fork

    /// Branch the current session at the selected message. Copies the CLI jsonl up
    /// to (and including) the matching line into a fresh sid so the resumed
    /// conversation keeps full prior context — the original session is left
    /// untouched, and the window switches to the new branch.
    func forkFromHere(messageId: UUID, in window: WindowState) async {
        guard let sid = window.currentSessionId,
              !window.pendingPlaceholderIds.contains(sid) else {
            logger.warning("forkFromHere: no committed session to fork")
            return
        }
        guard let project = window.selectedProject else { return }

        let snapshot = sessionStates[sid]?.allMessages ?? []
        guard let message = snapshot.first(where: { $0.id == messageId }) else { return }

        if isStreaming(in: window) {
            await cancelStreaming(in: window)
        }

        let mixed = allSessionSummaries.first(where: { $0.id == sid })?.origin == .mixed
        if (mixed || (window.sessionModel ?? selectedModel).hasPrefix(CodexService.prefix)),
           let index = snapshot.firstIndex(where: { $0.id == messageId }) {
            // A Codex fork boundary is a complete turn. Branch before a selected
            // user prompt and leave that prompt available to edit.
            let count = message.role == .user ? index : index + 1
            if count == 0 {
                let model = window.sessionModel
                startNewChat(in: window)
                window.sessionModel = model
            } else if mixed {
                guard await forkMixed(snapshot: Array(snapshot.prefix(count)), from: sid, in: window) else { return }
            } else {
                guard await forkCodex(snapshot: Array(snapshot.prefix(count)), sessionID: sid, in: window) else { return }
            }
            if message.role == .user { window.inputText = message.content }
            return
        }

        guard let newSid = await cliStore.forkSession(
            fromSid: sid,
            cwd: project.path,
            atMessageTimestamp: message.timestamp,
            role: message.role
        ) else {
            logger.error("forkFromHere: cliStore.forkSession returned nil")
            return
        }

        // Normalize the copied jsonl so the branch shows up in the external
        // `claude --resume` picker, matching how Clarc-spawned sessions are exposed.
        await cliStore.exposeToPicker(sid: newSid, cwd: project.path)

        guard let forked = await cliStore.loadFullSession(
            sid: newSid,
            cwd: project.path,
            projectId: project.id
        ) else {
            logger.error("forkFromHere: failed to load forked session \(newSid)")
            return
        }

        allSessionSummaries.removeAll { $0.id == newSid }
        allSessionSummaries.insert(forked.summary, at: 0)
        switchToSession(forked, messages: forked.messages, in: window)
        window.requestInputFocus = true
    }

    private func forkMixed(snapshot: [ChatMessage], from source: String, in window: WindowState) async -> Bool {
        guard let project = window.selectedProject else { return false }
        let session = ChatSession(id: UUID().uuidString, projectId: project.id,
                                  title: String((snapshot.first?.content ?? ChatSession.defaultTitle).prefix(50)),
                                  messages: snapshot, model: window.sessionModel ?? selectedModel,
                                  effort: window.sessionEffort, permissionMode: window.sessionPermissionMode, origin: .mixed)
        do {
            try await persistence.saveSession(session)
            allSessionSummaries.insert(session.summary, at: 0)
            guard window.currentSessionId == source else { return false }
            switchToSession(session, messages: snapshot, in: window)
            return true
        } catch {
            handleError(error, in: window)
            return false
        }
    }

    private func forkCodex(snapshot: [ChatMessage], sessionID: String, in window: WindowState) async -> Bool {
        guard let project = window.selectedProject, let lastTurn = snapshot.compactMap(\.codexTurnID).last else {
            addErrorMessage("No completed Codex turn at this point.", in: window)
            return false
        }
        do {
            let response = try await codex.call(path: claude.resolvedShellPath(), method: "thread/fork",
                params: ["threadId": sessionID, "lastTurnId": lastTurn, "cwd": project.path])
            guard let thread = response["thread"] as? [String: Any], let sid = thread["id"] as? String else {
                throw CodexConnection.error("Codex returned no forked thread ID")
            }
            let session = ChatSession(id: sid, projectId: project.id, title: snapshot.first?.content ?? "Codex",
                messages: snapshot, model: window.sessionModel ?? selectedModel, effort: window.sessionEffort,
                permissionMode: window.sessionPermissionMode, origin: .codex)
            try await persistence.saveSession(session)
            allSessionSummaries.insert(session.summary, at: 0)
            guard window.currentSessionId == sessionID else { return false }
            switchToSession(session, messages: snapshot, in: window)
            return true
        } catch { handleError(error, in: window); return false }
    }

    // MARK: - Send Message

    private func sendQueuedNow(_ id: UUID, in window: WindowState) async {
        guard let index = window.messageQueue.firstIndex(where: { $0.id == id }) else { return }
        let key = window.currentSessionId ?? window.newSessionKey
        let state = stateForSession(key)
        guard let streamID = state.activeStreamId else {
            let message = window.messageQueue.remove(at: index)
            await send(message, in: window)
            return
        }
        if state.streamingTail?.provider == .claude {
            // The existing queue drain sends the first item after cancellation.
            let message = window.messageQueue.remove(at: index)
            window.messageQueue.insert(message, at: 0)
            await cancelStreaming(in: window)
            return
        }
        guard state.streamingTail?.codexTurnStarted == true else { return }
        let queued = window.messageQueue.remove(at: index)
        let (attachments, files) = AttachmentFactory.resolvingClipboardImages(queued.attachments)
        let prompt = buildPromptWithAttachments(queued.text, attachments: attachments)
        do {
            try await codex.steer(id: streamID, prompt: prompt,
                                  images: attachments.filter { $0.type == .image }.map(\.path), temporaryFiles: files)
            flushPendingUpdates(for: key)
            let message = ChatMessage(role: .user, content: queued.text, attachments: attachments)
            updateState(key) { state in
                if state.activeStreamId == streamID {
                    state.streamingTail?.messages.append(message)
                    state.streamingTail?.needsNewMessage = true
                } else {
                    state.committedMessages.append(message)
                }
            }
        } catch {
            for path in files { try? FileManager.default.removeItem(atPath: path) }
            if window.currentSessionId == key {
                window.messageQueue.insert(queued, at: min(index, window.messageQueue.count))
            } else {
                var queue = window.draftQueues[key] ?? []
                queue.insert(queued, at: min(index, queue.count))
                window.draftQueues[key] = queue
            }
            updateState(key) { $0.localAddendum.append(ChatMessage(role: .assistant, content: error.localizedDescription, isError: true)) }
        }
    }

    func send(_ queued: QueuedMessage? = nil, in window: WindowState) async {
        let prompt = (queued?.text ?? window.inputText).trimmingCharacters(in: .whitespacesAndNewlines)
        let currentAttachments = queued?.attachments ?? window.attachments
        guard !prompt.isEmpty || !currentAttachments.isEmpty else { return }

        // First send into a project may be the moment its CLI directory is
        // created. Re-attempt the watch (no-op if already active).
        if let project = window.selectedProject {
            watchProjectDirectory(project)
        }

        // S2: warn (in logs) if another process touched the same jsonl very
        // recently — likely a `claude` running in the terminal on the same
        // session. We don't block, but the operator can spot it after the fact.
        if let sid = window.currentSessionId,
           let cwd = window.selectedProject?.path,
           cliStore.detectExternalActivity(sid: sid, cwd: cwd, withinSeconds: 5) {
            logger.warning("Session \(sid, privacy: .public) jsonl was modified within 5s — another claude process may be active")
        }

        if queued == nil {
            window.inputText = ""
            window.draftTexts.removeValue(forKey: window.draftKey)
            window.draftAttachments.removeValue(forKey: window.draftKey)
            window.attachments = []
        }
        if currentAttachments.isEmpty, await handleNativeSlashCommand(prompt, in: window) { return }

        let (resolvedAttachments, tempFilePaths) = AttachmentFactory.resolvingClipboardImages(currentAttachments)
        let fullPrompt = buildPromptWithAttachments(prompt, attachments: resolvedAttachments)

        await sendPrompt(fullPrompt, displayText: prompt, attachments: resolvedAttachments,
                         tempFilePaths: tempFilePaths, in: window)
    }

    /// Slash commands handled natively. Returns true if handled.
    private func handleNativeSlashCommand(_ text: String, in window: WindowState) async -> Bool {
        guard text.hasPrefix("/") else { return false }
        let parts = text.split(separator: " ", maxSplits: 1)
        let command = parts.first.map { String($0.dropFirst()) } ?? ""

        if (window.sessionModel ?? selectedModel).hasPrefix(CodexService.prefix) {
            if command == "fast" {
                let model = window.sessionModel ?? selectedModel
                guard let entry = codexModel(for: model), !entry.serviceTiers.isEmpty else {
                    addErrorMessage(String(localized: "No speed options available for this model."), in: window)
                    return true
                }
                switch parts.dropFirst().first?.lowercased() {
                case nil:
                    if let fast = entry.serviceTiers.first(where: { $0.name.lowercased() == "fast" || $0.id == "fast" }) {
                        let current = speed(for: model) ?? entry.defaultServiceTier
                        setSpeed(current == fast.id ? "default" : fast.id, for: model)
                    } else {
                        window.showEffortPicker = true
                    }
                case "off": setSpeed("default", for: model)
                case "auto": setSpeed(nil, for: model)
                case let argument?:
                    let name = argument == "on" ? "fast" : argument
                    if let tier = entry.serviceTiers.first(where: { $0.name.lowercased() == name || $0.id == name }) {
                        setSpeed(tier.id, for: model)
                    } else {
                        window.showEffortPicker = true
                    }
                }
                return true
            }
            if command == "codex" {
                await launchTerminal(title: "Codex", in: window)
                return true
            }
            if SlashCommandRegistry.codexTerminalCommands.contains(command) {
                await sendInteractiveCommand(text, in: window)
                return true
            }
        }
        switch command {
        case "fast":
            let model = window.sessionModel ?? selectedModel
            guard let enabled = claudeFastMode(for: model) else {
                addErrorMessage(String(localized: "No speed options available for this model."), in: window)
                return true
            }
            switch parts.dropFirst().first?.lowercased() {
            case nil: setClaudeFastMode(!enabled, for: model)
            case "on": setClaudeFastMode(true, for: model)
            case "off", "auto": setClaudeFastMode(false, for: model)
            default: window.showEffortPicker = true
            }
            return true
        case "clear", "reset", "new":
            startNewChat(in: window)
            return true
        case "model":
            if parts.count > 1 {
                let arg = String(parts[1]).trimmingCharacters(in: .whitespaces)
                let normalized = arg.lowercased()
                let matched = availableModels.first { $0.lowercased() == normalized || $0.lowercased() == CodexService.prefix + normalized }
                    ?? (normalized == "codex" ? CodexService.defaultModel : nil)
                    ?? arg
                setSessionModel(matched, in: window)
            } else {
                window.showModelPicker = true
            }
            return true
        case "effort":
            if parts.count > 1 {
                let arg = String(parts[1]).trimmingCharacters(in: .whitespaces).lowercased()
                setSessionEffort(validatedEffort(arg, for: window.sessionModel ?? selectedModel), in: window)
            } else {
                window.showEffortPicker = true
            }
            return true
        default:
            return false
        }
    }

    // MARK: - Send Slash Command

    func sendSlashCommand(_ command: String, in window: WindowState) async {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        if await handleNativeSlashCommand(trimmed, in: window) { return }

        let baseName = trimmed.split(separator: " ", maxSplits: 1)
            .first.map { String($0.dropFirst()) } ?? ""

        let isInteractive = SlashCommandRegistry.commands
            .first { $0.name == baseName || $0.aliases.contains(baseName) }?.isInteractive ?? false

        if isInteractive {
            await sendInteractiveCommand(trimmed, in: window)
        } else {
            await sendPrompt(trimmed, in: window)
        }
    }

    private func sendInteractiveCommand(_ command: String, in window: WindowState) async {
        let title = command.trimmingCharacters(in: .whitespaces)
        await launchTerminal(title: title, initialCommand: command, in: window)
    }

    func runTerminalCommand(_ command: String, in window: WindowState) async {
        let title = command.trimmingCharacters(in: .whitespaces)
        await launchTerminal(title: title, initialCommand: command, rawShell: true, in: window)
    }

    func openTerminal(in window: WindowState) async {
        if window.showInspector && window.inspectorTab == .terminal {
            window.showInspector = false
        } else {
            window.inspectorTab = .terminal
            window.showInspector = true
        }
    }

    private func launchTerminal(
        title: String,
        initialCommand: String? = nil,
        reportToChat: Bool = true,
        rawShell: Bool = false,
        in window: WindowState
    ) async {
        guard let project = window.selectedProject else {
            handleError(AppError.noProjectSelected, in: window)
            return
        }

        let sessionKey = window.currentSessionId ?? window.newSessionKey
        let model = window.sessionModel ?? selectedModel
        var executable = "/bin/zsh"
        let arguments: [String]
        if rawShell {
            guard let initialCommand else { return }
            // Run the shortcut on the popup's PTY, then keep that PTY attached
            // to an interactive shell in the resulting directory and environment.
            arguments = ["-ilc", #"eval "$1"; exec /bin/zsh -i"#, "zsh", initialCommand]
        } else if model.hasPrefix(CodexService.prefix) {
            let mode = window.sessionPermissionMode ?? defaultPermissionMode(for: model)
            let policy = CodexService.policy(for: mode)
            var options = ["--sandbox", policy.sandbox, "--ask-for-approval", policy.approval,
                           "-c", "approvals_reviewer=" + policy.reviewer]
            let resolved = model == CodexService.defaultModel ? codexCatalog.first(where: { $0.isDefault })?.id : String(model.dropFirst(CodexService.prefix.count))
            if let resolved { options += ["--model", resolved] }
            if let effort = window.sessionEffort ?? defaultEffort(for: model), efforts(for: model).contains(effort) {
                options += ["-c", "model_reasoning_effort=" + effort]
            }
            if let tier = speed(for: model) { options += ["-c", "service_tier=" + tier] }
            if let sid = window.currentSessionId, UUID(uuidString: sid) != nil,
               allSessionSummaries.first(where: { $0.id == sid })?.origin == .codex {
                options = ["resume"] + options + [sid]
            }
            executable = "/usr/bin/env"
            arguments = ["PATH=" + (await claude.resolvedShellPath()), "codex"] + options
        } else {
            guard let binary = await claude.findClaudeBinary() else {
                handleError(AppError.claudeNotInstalled, in: window)
                return
            }
            arguments = ["-ilc", #"exec "$1""#, "zsh", binary]
        }

        guard window.selectedProject?.id == project.id,
              (window.currentSessionId ?? window.newSessionKey) == sessionKey,
              window.interactiveTerminal == nil else { return }
        window.interactiveTerminal = InteractiveTerminalState(
            title: title,
            provider: rawShell ? nil : provider(for: model),
            executable: executable,
            arguments: arguments,
            currentDirectory: project.path,
            initialCommand: rawShell ? nil : initialCommand,
            reportToChat: reportToChat,
            projectID: project.id,
            sessionID: window.currentSessionId
        )
    }

    func dismissInteractiveTerminal(exitCode: Int32?, in window: WindowState) {
        guard let terminal = window.interactiveTerminal else { return }
        window.interactiveTerminal = nil

        guard terminal.reportToChat else { return }

        // A notification can navigate this window while a terminal sheet is open.
        // A draft key is window-scoped, so reuse it only for its original project.
        if terminal.sessionID == nil,
           (window.currentSessionId != nil || terminal.projectID != window.selectedProject?.id) { return }
        let key = terminal.sessionID ?? window.newSessionKey
        updateState(key) { state in
            state.localAddendum.append(ChatMessage(role: .user, content: terminal.title))
            let result = exitCode.map { "Terminal exited with code \($0)" } ?? "Terminal closed by user"
            let toolCall = ToolCall(
                id: UUID().uuidString,
                name: InteractiveTerminalState.toolName,
                input: ["command": .string(terminal.title)],
                result: result,
                isError: exitCode.map { $0 != 0 } ?? false
            )
            state.localAddendum.append(ChatMessage(role: .assistant, blocks: [.toolCall(toolCall)]))
        }
        if let sessionID = terminal.sessionID, let projectID = terminal.projectID {
            Task { await saveSession(sessionId: sessionID, projectId: projectID,
                                     messages: stateForSession(sessionID).allMessages) }
        }
    }

    // MARK: - Shared Send Logic

    private func sendPrompt(
        _ prompt: String,
        displayText: String? = nil,
        attachments: [Attachment] = [],
        skipAppendingUserMessage: Bool = false,
        initialMessages: [ChatMessage]? = nil,
        tempFilePaths: [String] = [],
        in window: WindowState
    ) async {
        guard let project = window.selectedProject else {
            handleError(AppError.noProjectSelected, in: window)
            return
        }

        if isStreaming(in: window) {
            await cancelStreaming(in: window)
        }

        let streamId = UUID()
        let isNewSession = window.currentSessionId == nil
        let isPending = window.currentSessionId.map { window.pendingPlaceholderIds.contains($0) } ?? false

        let model = window.sessionModel ?? selectedModel
        let origin: SessionOrigin = model.hasPrefix(CodexService.prefix) ? .codex : .cliBacked
        if isNewSession {
            window.selectionEpoch &+= 1
            let tempId = "pending-\(streamId.uuidString)"
            window.currentSessionId = tempId
            window.insertPendingPlaceholder(tempId)
            let snapModel = window.sessionModel ?? selectedModel
            let snapEffort = window.sessionEffort
            let snapPermission = window.sessionPermissionMode
            updateState(tempId) { state in
                state.model = snapModel
                state.effort = snapEffort
                state.permissionMode = snapPermission
            }
        }

        let sessionKey = window.currentSessionId!

        // Apply initialMessages if provided
        if let initial = initialMessages {
            updateState(sessionKey) { $0.committedMessages = initial }
        }

        if !isNewSession, !isPending, initialMessages == nil,
           stateForSession(sessionKey).committedMessages.isEmpty,
           let summary = allSessionSummaries.first(where: { $0.id == sessionKey }) {
            let saved = await persistence.loadFullSession(summary: summary, cwd: project.path)
            guard window.currentSessionId == sessionKey, !isStreaming(in: window) else { return }
            if let saved, stateForSession(sessionKey).committedMessages.isEmpty {
                updateState(sessionKey) { $0.committedMessages = cleanLoadedMessages(saved.messages, origin: saved.origin) }
            }
        }
        if allSessionSummaries.first(where: { $0.id == sessionKey })?.origin == .mixed {
            await reconcileLastMixedTurn(sessionKey, projectID: project.id, cwd: project.path)
            guard window.currentSessionId == sessionKey, !isStreaming(in: window) else { return }
        }
        let mixed = prepareMixedSession(sessionKey, model: model)
        let cliSessionId = isNewSession || isPending || mixed ? nil : window.currentSessionId

        if !skipAppendingUserMessage {
            updateState(sessionKey) { state in
                state.committedMessages.append(ChatMessage(
                    role: .user,
                    content: displayText ?? prompt,
                    attachments: attachments
                ))
            }
        }

        updateState(sessionKey) { state in
            state.isStreaming = true
            state.activeStreamId = streamId
            state.streamingStartDate = Date()
            state.streamingTail = StreamingTail(provider: provider(for: model))
        }
        let currentPermissionMode = window.sessionPermissionMode ?? defaultPermissionMode(for: model)
        let currentEffort = window.sessionEffort ?? defaultEffort(for: model)
        let hookSettingsPath = await prepareClaudeHooks(model: model, sessionID: cliSessionId, cwd: project.path,
                                                        mode: currentPermissionMode, effort: currentEffort)

        if isNewSession {
            let titleText = prompt.count > 50 ? String(prompt.prefix(50)) + "..." : prompt
            let placeholder = ChatSession(id: sessionKey, projectId: project.id, title: titleText, messages: [], model: model, origin: origin)
            allSessionSummaries.insert(placeholder.summary, at: 0)
        } else {
            await saveCurrentSession(in: window)
        }

        guard sessionStates[sessionKey]?.activeStreamId == streamId else {
            for path in tempFilePaths { try? FileManager.default.removeItem(atPath: path) }
            return
        }
        let task = Task { [weak self, window] in
            defer {
                for path in tempFilePaths { try? FileManager.default.removeItem(atPath: path) }
            }
            guard let self, self.sessionStates[sessionKey]?.activeStreamId == streamId else { return }
            await self.processStream(
                streamId: streamId,
                prompt: prompt,
                cwd: project.path,
                mixed: mixed,
                cliSessionId: cliSessionId,
                internalSessionKey: sessionKey,
                model: model,
                images: attachments.filter { $0.type == .image }.map(\.path),
                effort: currentEffort,
                hookSettingsPath: hookSettingsPath,
                permissionMode: currentPermissionMode,
                projectId: project.id,
                window: window
            )
        }
        sessionStates[sessionKey, default: SessionStreamState()].streamTask = task
    }

    private func prepareClaudeHooks(model: String, sessionID: String?, cwd: String, mode: PermissionMode, effort: String?) async -> String? {
        guard !model.hasPrefix(CodexService.prefix) else { return nil }
        if claudeCatalog.isEmpty, let binary = await claude.findClaudeBinary() {
            await loadClaudeModels(binary: binary)
        }
        await permission.refreshRunToken()
        if let sessionID { await permission.registerSession(sid: sessionID, projectKey: cwd, mode: mode) }
        do {
            return try await permission.writeHookSettingsFile(
                permissionMode: mode,
                ultracode: validatedEffort(effort, for: model) == "ultracode",
                fastMode: claudeFastMode(for: model)
            )
        } catch {
            logger.error("Failed to write hook settings: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Stream Processing

    private func stateForSession(_ key: String) -> SessionStreamState {
        sessionStates[key] ?? SessionStreamState()
    }

    private func updateState(_ key: String, _ mutate: (inout SessionStreamState) -> Void) {
        guard var state = sessionStates[key] else {
            var fresh = SessionStreamState()
            mutate(&fresh)
            sessionStates[key] = fresh
            return
        }
        mutate(&state)
        sessionStates[key] = state
    }

    /// Promote any in-flight `streamingTail.messages` into `committedMessages` (with
    /// `isStreaming` cleared) and drop the tail. No-op when no tail is present.
    private func promoteTailToCommitted(for key: String) {
        guard var s = sessionStates[key], let tail = s.streamingTail else { return }
        s.committedMessages += tail.messages.map { msg in
            var m = msg
            m.responseProvider = tail.provider
            m.isStreaming = false
            return m
        }
        s.streamingTail = nil
        sessionStates[key] = s
    }

    private func finalizeStreamSession(
        for sessionKey: String,
        completed: Bool = false,
        extraMutations: ((inout SessionStreamState) -> Void)? = nil
    ) {
        flushPendingUpdates(for: sessionKey)
        updateState(sessionKey) { state in
            state.flushTask?.cancel()
            state.flushTask = nil
            state.isStreaming = false
            state.isThinking = false
            state.activeStreamId = nil
            state.streamTask = nil

            if state.streamingTail != nil {
                state.streamingTail!.needsNewMessage = false
                state.streamingTail!.activeToolId = nil
                state.streamingTail!.activeToolInputBuffer = ""
                state.streamingTail!.textDeltaBuffer = ""
                state.streamingTail!.pendingToolResults.removeAll()
                state.streamingTail!.activeThinkingId = nil
                state.streamingTail!.thinkingDeltaBuffer = ""
                state.streamingTail!.thinkingStartDate = nil

                if let idx = state.streamingTail!.messages.indices.reversed().first(where: {
                    state.streamingTail!.messages[$0].role == .assistant && state.streamingTail!.messages[$0].isStreaming
                }) {
                    state.streamingTail!.messages[idx].isStreaming = false
                    state.streamingTail!.messages[idx].isResponseComplete = completed
                    state.streamingTail!.messages[idx].finalizeToolCalls()
                    if let start = state.streamingStartDate {
                        state.streamingTail!.messages[idx].duration = Date().timeIntervalSince(start)
                    }
                    Self.stripNoOpText(at: idx, in: &state.streamingTail!.messages)
                }
            }

            extraMutations?(&state)

            state.streamingStartDate = nil
        }
    }

    /// Drop "No response requested." text blocks from the assistant message
    /// at `idx`. If the message has no blocks left after the strip, remove
    /// it entirely. Called at turn-finalization sites — the marker is the
    /// model's response when a turn arrives without a user prompt
    /// (ScheduleWakeup, hook re-entry) and reads as noise in the chat UI.
    private static func stripNoOpText(at idx: Int, in messages: inout [ChatMessage]) {
        guard messages.indices.contains(idx) else { return }
        messages[idx].blocks.removeAll { block in
            guard let text = block.text else { return false }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || CLIMetaEnvelope.isNoResponseRequested(trimmed)
        }
        if messages[idx].blocks.isEmpty {
            messages.remove(at: idx)
        }
    }

    /// Convert on the first cross-provider send so simply browsing the model picker
    /// never changes which transcript owns the conversation.
    private func prepareMixedSession(_ id: String, model: String) -> Bool {
        guard let index = allSessionSummaries.firstIndex(where: { $0.id == id }),
              !id.hasPrefix("pending-") else { return false }
        let origin = allSessionSummaries[index].origin
        if origin == .mixed { return true }
        guard (origin == .codex) != model.hasPrefix(CodexService.prefix) else { return false }
        if origin == .cliBacked || origin == .codex {
            updateState(id) { state in
                if let i = state.committedMessages.lastIndex(where: { $0.role == .user }),
                   let last = state.committedMessages.last, last.role == .assistant, !last.isError {
                    state.committedMessages[i].providerTurn = ProviderTurn(conversation: id,
                        provider: ChatProvider(usesCodex: origin == .codex), session: id, through: last.id)
                }
            }
        }
        allSessionSummaries[index].origin = .mixed
        return true
    }

    /// Read only. Require an exact request marker and a provider-confirmed final
    /// answer before attaching recovered text to the local conversation.
    private func reconcileLastMixedTurn(_ id: String, projectID: UUID, cwd: String) async {
        let messages = stateForSession(id).committedMessages
        guard let index = messages.lastIndex(where: { $0.role == .user }),
              let turn = messages[index].providerTurn, turn.conversation == id,
              turn.through == nil, let sid = turn.session, !stateForSession(id).isStreaming else { return }
        let marker = "[Clarc turn " + messages[index].id.uuidString + "]\n"
        let text: String?
        switch turn.provider {
        case .claude:
            text = await claude.completedReply(sessionID: sid, cwd: cwd, marker: marker)
        case .openAI:
            text = await codex.completedReply(sessionID: sid, path: claude.resolvedShellPath(), marker: marker)
        }
        guard let text, !text.isEmpty, !stateForSession(id).isStreaming,
              stateForSession(id).committedMessages == messages else { return }
        updateState(id) { state in
            let cursor: UUID
            if let last = state.committedMessages.last, last.role == .assistant, last.content == text, !last.isError {
                cursor = last.id
            } else {
                var answer = ChatMessage(role: .assistant, content: text, isResponseComplete: true)
                answer.responseProvider = turn.provider
                state.committedMessages.append(answer)
                cursor = answer.id
            }
            state.committedMessages[index].providerTurn?.through = cursor
        }
        await saveSession(sessionId: id, projectId: projectID, messages: stateForSession(id).allMessages)
    }

    static func mixedPrompt(history: [ChatMessage], request: String) -> String {
        let history = history.filter { !$0.isError && !$0.isCompactBoundary }.map { message in
            var parts = message.blocks.compactMap { block -> String? in
                if let text = block.text { return text }
                guard let tool = block.toolCall else { return nil }
                let data = try? JSONEncoder().encode(tool.input)
                let input = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                return [tool.name, input, tool.result].compactMap { $0 }.joined(separator: " ")
            }
            parts += message.attachmentPaths.map { "Attachment: " + $0.name + " " + $0.path }
            if let turn = message.providerTurn, turn.through == nil {
                parts.insert("Past request; completion unknown. Do not repeat its actions.", at: 0)
            }
            let speaker = message.responseProvider.map { $0 == .openAI ? "assistant (Codex)" : "assistant (Claude)" }
            return [speaker ?? message.role.rawValue, parts.joined(separator: "\n")]
        }
        guard !history.isEmpty,
              let data = try? JSONEncoder().encode(history),
              let text = String(data: data, encoding: .utf8) else { return request }
        return "Earlier conversation (JSON role/content pairs, for reference):\n" + text
            + "\n\nCurrent user request:\n" + request
    }

    private func processStream(
        streamId: UUID,
        prompt: String,
        cwd: String,
        mixed: Bool,
        cliSessionId: String?,
        internalSessionKey: String,
        model: String?,
        images: [String] = [],
        effort: String? = nil,
        hookSettingsPath: String?,
        permissionMode: PermissionMode = .default,
        projectId: UUID,
        window: WindowState
    ) async {
        let streamStart = Date()
        logger.info("[Stream:UI] starting processStream (cli=\(cliSessionId ?? "new"), key=\(internalSessionKey))")

        var sessionKey = internalSessionKey

        let isCodex = model?.hasPrefix(CodexService.prefix) == true
        var nativeID = cliSessionId
        var newClaudeID: String?
        var outgoing = prompt
        var fullPromptOnMissingThread: (() -> String)?
        var requestID: UUID?
        if mixed {
            let provider = ChatProvider(usesCodex: isCodex)
            let messages = stateForSession(sessionKey).committedMessages
            guard let userIndex = messages.indices.last, messages[userIndex].role == .user else { return }
            let history = Array(messages[..<userIndex])
            let checkpoint = history.compactMap(\.providerTurn).last {
                $0.conversation == sessionKey && $0.provider == provider
            }
            var unseen = history[...]
            if let checkpoint, let cursor = checkpoint.through, let sid = checkpoint.session,
               let seen = history.firstIndex(where: { $0.id == cursor }) {
                nativeID = sid
                unseen = history.suffix(from: seen + 1)
            }
            if !isCodex, let sid = nativeID {
                let url = await cliStore.directory(forCwd: cwd).appendingPathComponent(sid + ".jsonl")
                if !FileManager.default.fileExists(atPath: url.path) {
                    nativeID = nil
                    unseen = history[...]
                }
                guard !Task.isCancelled, stateForSession(sessionKey).activeStreamId == streamId else { return }
            }
            if !isCodex && nativeID == nil { newClaudeID = UUID().uuidString.lowercased() }
            let request = messages[userIndex].id
            requestID = request
            outgoing = "[Clarc turn " + request.uuidString + "]\n" + Self.mixedPrompt(history: Array(unseen), request: prompt)
            if isCodex, nativeID != nil {
                fullPromptOnMissingThread = {
                    "[Clarc turn " + request.uuidString + "]\n" + Self.mixedPrompt(history: history, request: prompt)
                }
            }
            updateState(sessionKey) { state in
                state.committedMessages[userIndex].providerTurn = ProviderTurn(
                    conversation: sessionKey, provider: provider, session: nativeID ?? newClaudeID)
            }
            guard await saveSession(sessionId: sessionKey, projectId: projectId, messages: stateForSession(sessionKey).allMessages) else {
                finalizeStreamSession(for: sessionKey)
                updateState(sessionKey) { $0.localAddendum.append(ChatMessage(role: .assistant, content: "Could not save the conversation. The request was not sent.", isError: true)) }
                return
            }
            guard !Task.isCancelled, stateForSession(sessionKey).activeStreamId == streamId else { return }
        }
        let stream: AsyncStream<StreamEvent>
        if isCodex, let model {
            let path = await claude.resolvedShellPath()
            guard !Task.isCancelled else { return }
            if codexCatalog.isEmpty {
                codexCatalog = (try? await codex.models(path: path)) ?? []
                guard !Task.isCancelled else { return }
            }
            let effectiveModel: String
            if model == CodexService.defaultModel, let accountDefault = codexCatalog.first(where: { $0.isDefault }) {
                effectiveModel = CodexService.prefix + accountDefault.id
            } else { effectiveModel = model }
            let beforeTurn: ((String) async throws -> Void)? = requestID.map { request in
                { [weak self] sid in
                    guard let self, self.stateForSession(internalSessionKey).activeStreamId == streamId,
                          let i = self.stateForSession(internalSessionKey).committedMessages.lastIndex(where: { $0.id == request })
                    else { throw CancellationError() }
                    if self.stateForSession(internalSessionKey).committedMessages[i].providerTurn?.session != sid {
                        self.updateState(internalSessionKey) { $0.committedMessages[i].providerTurn?.session = sid }
                        guard await self.saveSession(sessionId: internalSessionKey, projectId: projectId,
                                                     messages: self.stateForSession(internalSessionKey).allMessages)
                        else { throw CocoaError(.fileWriteUnknown) }
                    }
                    guard self.stateForSession(internalSessionKey).activeStreamId == streamId else { throw CancellationError() }
                }
            }
            stream = codex.send(id: streamId, path: path, cwd: cwd, session: nativeID, model: effectiveModel,
                                effort: effort.flatMap { efforts(for: model).contains($0) ? $0 : nil } ?? defaultEffort(for: model),
                                serviceTier: speed(for: model), mode: permissionMode, prompt: outgoing, images: images, missingThreadPrompt: fullPromptOnMissingThread, beforeTurn: beforeTurn) { [weak self] method, params, reply in
                self?.codexRequests.append(.init(streamID: streamId, window: window, cwd: cwd, method: method, params: params, reply: reply))
            }
        } else {
            stream = await claude.send(
                streamId: streamId,
                prompt: outgoing,
                cwd: cwd,
                sessionId: nativeID,
                newSessionID: newClaudeID,
                model: model,
                effort: model.flatMap { validatedEffort(effort, for: $0) ?? defaultEffort(for: $0) },
                hookSettingsPath: hookSettingsPath,
                permissionMode: permissionMode
            )
        }
        defer { codexRequests.removeAll { $0.streamID == streamId } }
        startFlushTimer(for: sessionKey)

        var eventCount = 0
        var lastEventTime = Date()

        do {
            for await event in stream {
                eventCount += 1
                let gap = Date().timeIntervalSince(lastEventTime)
                lastEventTime = Date()

                guard !Task.isCancelled else {
                    logger.info("[Stream:UI] task cancelled after \(eventCount) events")
                    break
                }

                let ownsSession = stateForSession(sessionKey).activeStreamId == streamId

                if !ownsSession {
                    if !mixed, case .result(let resultEvent) = event {
                        logger.info("[Stream:UI] event #\(eventCount) .result received after losing ownership — saving to disk")
                        await claude.closeStdin(streamId: streamId)
                        if sessionKey != resultEvent.sessionId {
                            if let state = sessionStates.removeValue(forKey: sessionKey) {
                                sessionStates[resultEvent.sessionId] = state
                            }
                            lastCommittedReloadKey.removeValue(forKey: sessionKey)
                            sessionKey = resultEvent.sessionId
                        }
                        let msgs = stateForSession(sessionKey).allMessages
                        if !msgs.isEmpty {
                            await saveSession(sessionId: resultEvent.sessionId, projectId: projectId, messages: msgs)
                        }
                    } else {
                        logger.debug("[Stream:UI] event #\(eventCount) — stream \(streamId) no longer owns session \(sessionKey), skipping")
                    }
                    continue
                }

                switch event {
                case .system(let systemEvent):
                    logger.info("[Stream:UI] event #\(eventCount) .system (gap=\(String(format: "%.1f", gap))s)")
                    if let model = systemEvent.model {
                        updateState(sessionKey) { $0.activeModelName = model }
                    }
                    // Only the `init` event carries the authoritative conversation session id.
                    // Hook lifecycle events (hook_started/hook_response) are emitted with the
                    // SessionStart hook's own session id — treating those as the conversation
                    // would re-key state to a bogus id and insert a phantom history entry that
                    // vanishes when the turn ends and the list is rebuilt from disk.
                    if systemEvent.subtype == "init", let sid = systemEvent.sessionId {
                        if !isCodex { await permission.registerSession(sid: sid, projectKey: cwd, mode: permissionMode) }
                        if mixed {
                            if let requestID, let i = stateForSession(sessionKey).committedMessages.lastIndex(where: { $0.id == requestID }),
                               stateForSession(sessionKey).committedMessages[i].providerTurn?.session != sid {
                                updateState(sessionKey) { $0.committedMessages[i].providerTurn?.session = sid }
                                await saveSession(sessionId: sessionKey, projectId: projectId, messages: stateForSession(sessionKey).allMessages)
                            }
                            break
                        }
                        if sessionKey != sid {
                            let oldKey = sessionKey
                            if let state = sessionStates.removeValue(forKey: oldKey) {
                                sessionStates[sid] = state
                            }
                            lastCommittedReloadKey.removeValue(forKey: oldKey)
                            migrateDraftState(from: oldKey, to: sid, in: window)
                            sessionKey = sid
                            startFlushTimer(for: sid)

                            // If this is the foreground session, also update window.currentSessionId.
                            // A stream detached to the background (user switched projects or
                            // started a new chat) must NOT hijack the window here — otherwise the
                            // old session's messages bleed into whatever the window now shows.
                            if isForegroundStream(oldKey, in: window) { window.currentSessionId = sid }
                        }

                        let expectedPlaceholder = "pending-\(streamId.uuidString)"
                        if window.pendingPlaceholderIds.contains(expectedPlaceholder),
                           let idx = allSessionSummaries.firstIndex(where: { $0.id == expectedPlaceholder }) {
                            let old = allSessionSummaries[idx]
                            let replacement = ChatSession(
                                id: sid,
                                projectId: old.projectId,
                                title: old.title,
                                messages: [],
                                createdAt: old.createdAt,
                                updatedAt: Date(),
                                origin: old.origin
                            )
                            allSessionSummaries.removeAll { $0.id == expectedPlaceholder || $0.id == sid }
                            allSessionSummaries.insert(replacement.summary, at: 0)
                            window.removePendingPlaceholder(expectedPlaceholder)
                        } else {
                            if window.pendingPlaceholderIds.contains(expectedPlaceholder) {
                                window.removePendingPlaceholder(expectedPlaceholder)
                                allSessionSummaries.removeAll { $0.id == expectedPlaceholder }
                            }

                            // A retry reuses the same pending session key (oldKey) with a new streamId,
                            // so expectedPlaceholder won't match oldKey. Clean up the stale placeholder
                            // here to prevent the old entry from persisting as a duplicate in history.
                            let oldKey = sessionKey == sid ? internalSessionKey : sessionKey
                            if oldKey != expectedPlaceholder && window.pendingPlaceholderIds.contains(oldKey) {
                                allSessionSummaries.removeAll { $0.id == oldKey }
                                window.removePendingPlaceholder(oldKey)
                            }

                            if !allSessionSummaries.contains(where: { $0.id == sid }),
                               let project = projects.first(where: { $0.id == projectId }) {
                                let msgs = stateForSession(sessionKey).allMessages
                                let firstUserContent = msgs.first(where: { $0.role == .user })?.content
                                let title: String
                                if let content = firstUserContent {
                                    title = content.count > 50 ? String(content.prefix(50)) + "..." : content
                                } else {
                                    title = "New Session"
                                }
                                let newSession = ChatSession(id: sid, projectId: project.id, title: title, messages: [], updatedAt: Date(), model: model, origin: isCodex ? .codex : .cliBacked)
                                allSessionSummaries.insert(newSession.summary, at: 0)
                            }
                        }
                    }

                    if systemEvent.subtype == "compact_boundary" {
                        updateState(sessionKey) { state in
                            state.recordCompaction()
                        }
                    }

                case .codexTurn(let id):
                    updateState(sessionKey) { state in
                        state.streamingTail?.codexTurnStarted = true
                        if let index = state.committedMessages.lastIndex(where: { $0.role == .user }) {
                            state.committedMessages[index].codexTurnID = id
                        }
                    }
                case .codexText(let text, let itemID, let isReasoning):
                    if isReasoning {
                        flushPendingUpdates(for: sessionKey)
                        updateState(sessionKey) { state in
                            if state.streamingTail!.messages.last?.role != .assistant {
                                state.streamingTail!.messages.append(ChatMessage(role: .assistant, isStreaming: true))
                            }
                            let last = state.streamingTail!.messages.count - 1
                            state.streamingTail!.messages[last].appendThinkingDelta(text, blockId: itemID)
                        }
                    } else {
                        if let previous = sessionStates[sessionKey]?.streamingTail?.lastCodexTextItemID, previous != itemID {
                            flushPendingUpdates(for: sessionKey)
                            updateState(sessionKey) { $0.streamingTail!.needsNewMessage = true }
                        }
                        updateState(sessionKey) { state in
                            state.streamingTail!.lastCodexTextItemID = itemID
                            state.streamingTail!.textDeltaBuffer += text
                        }
                    }
                case .codexTool(let tool):
                    flushPendingUpdates(for: sessionKey)
                    updateState(sessionKey) { state in
                        if state.streamingTail!.messages.last?.role != .assistant {
                            state.streamingTail!.messages.append(ChatMessage(role: .assistant, isStreaming: true))
                        }
                        let last = state.streamingTail!.messages.count - 1
                        state.streamingTail!.messages[last].appendToolCall(tool)
                        state.streamingTail!.needsNewMessage = true
                    }
                case .assistant(let assistantMessage):
                    logger.debug("[Stream:UI] event #\(eventCount) .assistant (gap=\(String(format: "%.1f", gap))s, blocks=\(assistantMessage.content.count))")
                    // Claude also sends the completed assistant message after streaming its deltas.
                    updateState(sessionKey) { state in
                        guard !state.streamingTail!.receivedClaudeTextDelta else { return }
                        for block in assistantMessage.content {
                            if case .text(let text) = block, !text.isEmpty {
                                state.streamingTail!.textDeltaBuffer += text
                            }
                        }
                    }

                case .user(let userMessage):
                    guard !userMessage.toolResults.isEmpty else { continue }
                    updateState(sessionKey) { state in
                        state.streamingTail!.pendingToolResults.append(contentsOf: userMessage.toolResults)
                        state.streamingTail!.needsNewMessage = true
                    }

                case .result(let resultEvent):
                    let conversationID = mixed ? sessionKey : resultEvent.sessionId
                    logger.info("[Stream:UI] event #\(eventCount) .result (gap=\(String(format: "%.1f", gap))s, isError=\(resultEvent.isError), session=\(conversationID))")

                    // With `--input-format stream-json` the CLI stays alive waiting for more
                    // input. Close stdin on `result` so it exits cleanly.
                    if !isCodex {
                        await claude.closeStdin(streamId: streamId)
                        guard stateForSession(sessionKey).activeStreamId == streamId else { break }
                    }

                    if sessionKey != conversationID {
                        if let state = sessionStates.removeValue(forKey: sessionKey) {
                            sessionStates[conversationID] = state
                        }
                        lastCommittedReloadKey.removeValue(forKey: sessionKey)
                        migrateDraftState(from: sessionKey, to: conversationID, in: window)
                        sessionKey = conversationID
                    }

                    finalizeStreamSession(for: sessionKey, completed: !resultEvent.isError) { state in
                        if let context = resultEvent.contextWindow { state.lastTurnContextUsedPercentage = context.usedPercentage }
                        if let cost = resultEvent.totalCostUsd { state.costUsd = cost }
                        // Prefer the CLI-reported duration, but fall back to wall-clock
                        // when the result event omits duration_ms (or reports 0). Without
                        // this the cumulative session time stays 0 and persists as 0,
                        // even though per-message durations (also wall-clock) show fine.
                        if let duration = resultEvent.durationMs, duration > 0 {
                            state.durationMs += duration
                        } else if let start = state.streamingStartDate {
                            state.durationMs += Date().timeIntervalSince(start) * 1000
                        }
                        if let turns = resultEvent.totalTurns { state.turns += turns }
                        if let usage = resultEvent.usage {
                            state.inputTokens += usage.inputTokens
                            state.outputTokens += usage.outputTokens
                            state.cacheCreationTokens += usage.cacheCreationInputTokens
                            state.cacheReadTokens += usage.cacheReadInputTokens
                        }
                    }

                    // Promote in-flight tail into committed before disk reload
                    promoteTailToCommitted(for: conversationID)

                    if mixed, !resultEvent.isError, let requestID {
                        updateState(sessionKey) { state in
                            guard let i = state.committedMessages.lastIndex(where: { $0.id == requestID }) else { return }
                            let cursor = state.committedMessages.last?.id
                            state.committedMessages[i].providerTurn?.session = resultEvent.sessionId
                            state.committedMessages[i].providerTurn?.through = cursor
                        }
                    }
                    let isFg = isForegroundStream(sessionKey, in: window)
                    if isFg {
                        window.currentSessionId = conversationID
                    }
                    if resultEvent.isError {
                        let diagnostic = isCodex ? codex.takeError(streamId) : await claude.consumeStderr(for: streamId)
                        let error = resultEvent.errorMessage ?? diagnostic ?? (isCodex ? "Codex turn failed" : "Claude returned an error.")
                        updateState(sessionKey) { $0.localAddendum.append(ChatMessage(role: .assistant, content: error, isError: true)) }
                    }

                    await saveSession(
                        sessionId: conversationID,
                        projectId: projectId,
                        messages: stateForSession(sessionKey).allMessages
                    )

                    if !isCodex && !mixed { reloadCommittedFromDisk(sessionId: conversationID, projectId: projectId, cwd: cwd) }

                    if !resultEvent.isError {
                        let sid = conversationID
                        let key = sessionKey
                        let cwdCapture = cwd
                        Task { [weak self] in
                            guard let self, !isCodex, !mixed else { return }
                            if let pct = await claude.fetchContextPercentage(sessionId: sid, cwd: cwdCapture) {
                                sessionStates[key]?.lastTurnContextUsedPercentage = pct
                                await persistence.updateContextPercent(sessionId: sid, percent: pct)
                            }
                        }

                        if notificationsEnabled && !NSApp.isActive {
                            let title = allSessionSummaries.first(where: { $0.id == conversationID })?.title ?? "New Session"
                            let firstSentence = stateForSession(sessionKey).allMessages
                                .last(where: { $0.role == .assistant && !$0.isError })
                                .flatMap { msg -> String? in
                                    let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !text.isEmpty else { return nil }
                                    let sentence = text.components(separatedBy: CharacterSet(charactersIn: ".!?\n")).first ?? text
                                    return sentence.trimmingCharacters(in: .whitespaces)
                                } ?? ""
                            let pid = projectId
                            let sid = conversationID
                            Task { @MainActor in
                                await NotificationService.shared.postResponseComplete(title: title, body: firstSentence, projectId: pid, sessionId: sid)
                            }
                        }

                        // If this session is running in the background, automatically process any queued messages.
                        // Foreground sessions are handled by InputBarView via isStreaming onChange.
                        if !isFg {
                            await processBackgroundQueue(for: sessionKey, projectId: projectId, cwd: cwd, in: window)
                        }
                    }

                case .rateLimitEvent(let info):
                    logger.warning("[Stream:UI] event #\(eventCount) .rateLimitEvent (retrySec=\(info.retrySec ?? 0))")
                    if isForegroundStream(sessionKey, in: window),
                       let retry = info.retrySec, retry > 0 {
                        addErrorMessage("Rate limited. Retrying in \(Int(retry))s...", in: window)
                    }

                case .unknown(let raw):
                    if eventCount <= 5 || eventCount % 100 == 0 {
                        logger.debug("[Stream:UI] event #\(eventCount) .unknown (gap=\(String(format: "%.1f", gap))s, len=\(raw.count))")
                    }
                    handlePartialEvent(raw, for: sessionKey)
                }
            }

            let elapsed = Date().timeIntervalSince(streamStart)
            logger.info("[Stream:UI] stream ended after \(eventCount) events, \(String(format: "%.1f", elapsed))s total")

            // Consume any remaining stderr — used as error message content below.
            // If already consumed at result.isError time, this returns nil.
            let stderrOutput = isCodex ? codex.takeError(streamId) : await claude.consumeStderr(for: streamId)

            let isStillOwner = stateForSession(sessionKey).activeStreamId == streamId
            let stillStreaming = stateForSession(sessionKey).isStreaming
            if stillStreaming && isStillOwner {
                logger.warning("[Stream:UI] isStreaming was still true at stream end — forcing cleanup")
                finalizeStreamSession(for: sessionKey)
                // Promote partial tail on forced cleanup
                promoteTailToCommitted(for: sessionKey)

                if !Task.isCancelled {
                    let error = stderrOutput ?? (eventCount == 0 ? "No response received" : "Response was interrupted")
                    updateState(sessionKey) { $0.localAddendum.append(ChatMessage(role: .assistant, content: error, isError: true)) }
                }

                let msgs = stateForSession(sessionKey).allMessages
                if !msgs.isEmpty {
                    await saveSession(sessionId: sessionKey, projectId: projectId, messages: msgs)
                }
            } else if stillStreaming && !isStillOwner {
                let currentOwner = stateForSession(sessionKey).activeStreamId
                if currentOwner == nil {
                    logger.warning("[Stream:UI] stream \(streamId) ended — no active owner for session, forcing cleanup")
                    finalizeStreamSession(for: sessionKey)
                    // Promote partial tail on forced cleanup
                    promoteTailToCommitted(for: sessionKey)
                    let msgs = stateForSession(sessionKey).allMessages
                    if !msgs.isEmpty {
                        await saveSession(sessionId: sessionKey, projectId: projectId, messages: msgs)
                    }
                } else {
                    logger.info("[Stream:UI] stream \(streamId) ended but newer stream \(currentOwner!) owns session — skipping cleanup")
                }
            }
        }
    }

    // MARK: - Text Delta Throttle (50ms)

    private func startFlushTimer(for sessionKey: String) {
        stopFlushTimer(for: sessionKey)
        let capturedKey = sessionKey
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { break }
                self?.flushPendingUpdates(for: capturedKey)
            }
        }
        sessionStates[sessionKey, default: SessionStreamState()].flushTask = task
    }

    private func stopFlushTimer(for sessionKey: String) {
        sessionStates[sessionKey]?.flushTask?.cancel()
        sessionStates[sessionKey]?.flushTask = nil
    }

    /// Flush the in-flight thinking-delta buffer into its MessageBlock so the UI
    /// reflects the latest thinking text. Called from the 50ms timer (via
    /// flushPendingUpdates) and on content_block_stop.
    private func flushPendingThinking(for key: String) {
        guard var state = sessionStates[key],
              var tail = state.streamingTail,
              let thinkingId = tail.activeThinkingId,
              !tail.thinkingDeltaBuffer.isEmpty else { return }

        let delta = tail.thinkingDeltaBuffer
        tail.thinkingDeltaBuffer = ""

        if let idx = tail.messages.lastIndex(where: { $0.role == .assistant && $0.isStreaming }) {
            tail.messages[idx].appendThinkingDelta(delta, blockId: thinkingId)
        } else {
            var msg = ChatMessage(role: .assistant, isStreaming: true)
            msg.appendThinkingDelta(delta, blockId: thinkingId)
            tail.messages.append(msg)
        }

        state.streamingTail = tail
        sessionStates[key] = state
    }

    private func flushPendingUpdates(for key: String) {
        flushPendingThinking(for: key)

        guard var state = sessionStates[key] else { return }
        guard var tail = state.streamingTail else { return }

        let hasText = !tail.textDeltaBuffer.isEmpty
        let hasToolResults = !tail.pendingToolResults.isEmpty
        guard hasText || hasToolResults else { return }

        // Phase 1: Apply pending tool results to the last assistant message in tail
        if hasToolResults {
            let results = tail.pendingToolResults
            tail.pendingToolResults = []
            for (toolUseId, content, isError) in results {
                if let idx = tail.messages.lastIndex(where: { $0.toolCallIndex(id: toolUseId) != nil }) {
                    tail.messages[idx].setToolResult(id: toolUseId, result: content, isError: isError)
                }
            }
        }

        // Phase 2: Flush text delta buffer
        if hasText {
            let buffered = tail.textDeltaBuffer
            tail.textDeltaBuffer = ""

            if tail.needsNewMessage {
                if let idx = tail.messages.indices.last(where: { tail.messages[$0].isStreaming }) {
                    tail.messages[idx].isStreaming = false
                    tail.messages[idx].finalizeToolCalls()
                    Self.stripNoOpText(at: idx, in: &tail.messages)
                }
                tail.needsNewMessage = false
                tail.messages.append(ChatMessage(role: .assistant, content: buffered, isStreaming: true))
            } else if let idx = tail.messages.indices.last(where: { tail.messages[$0].isStreaming && tail.messages[$0].role == .assistant }) {
                tail.messages[idx].appendText(buffered)
            } else {
                tail.messages.append(ChatMessage(role: .assistant, content: buffered, isStreaming: true))
            }
        }

        state.streamingTail = tail
        sessionStates[key] = state
    }

    // MARK: - Stream Event Handler

    private func handlePartialEvent(_ raw: String, for sessionKey: String) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        let event: [String: Any]
        if let type = json["type"] as? String, type == "stream_event",
           let nested = json["event"] as? [String: Any] {
            event = nested
        } else {
            event = json
        }

        guard let eventType = event["type"] as? String else { return }

        switch eventType {
        case "message_start":
            updateState(sessionKey) { $0.streamingTail!.receivedClaudeTextDelta = false }
        case "content_block_start":
            guard let contentBlock = event["content_block"] as? [String: Any],
                  let blockType = contentBlock["type"] as? String else { return }

            if blockType == "tool_use" {
                guard let id = contentBlock["id"] as? String,
                      let name = contentBlock["name"] as? String else { return }
                let toolCall = ToolCall(id: id, name: name, input: [:])
                // Flush the text buffer first so text blocks are committed before tools
                flushPendingUpdates(for: sessionKey)
                updateState(sessionKey) { state in
                    state.isThinking = false
                    // needsNewMessage: new Claude turn after tool result — create a new ChatMessage
                    if state.streamingTail!.needsNewMessage {
                        if let idx = state.streamingTail!.messages.indices.reversed().first(where: { state.streamingTail!.messages[$0].role == .assistant && state.streamingTail!.messages[$0].isStreaming }) {
                            state.streamingTail!.messages[idx].isStreaming = false
                            state.streamingTail!.messages[idx].finalizeToolCalls()
                            Self.stripNoOpText(at: idx, in: &state.streamingTail!.messages)
                        }
                        state.streamingTail!.messages.append(ChatMessage(role: .assistant, isStreaming: true))
                        state.streamingTail!.needsNewMessage = false
                    } else if state.streamingTail!.messages.last?.role != .assistant || !(state.streamingTail!.messages.last?.isStreaming ?? false) {
                        state.streamingTail!.messages.append(ChatMessage(role: .assistant, isStreaming: true))
                    }
                    if let lastIndex = state.streamingTail!.messages.indices.last,
                       state.streamingTail!.messages[lastIndex].role == .assistant {
                        state.streamingTail!.messages[lastIndex].appendToolCall(toolCall)
                    }
                    // Ready to receive input_json_delta
                    state.streamingTail!.activeToolId = id
                    state.streamingTail!.activeToolInputBuffer = ""
                }
            } else if blockType == "text" {
                // New text block started — if needsNewMessage, prepare a new ChatMessage
                updateState(sessionKey) { state in
                    if state.streamingTail!.needsNewMessage {
                        // Keep the flag so a new message is created on the next text_delta flush
                        // (needsNewMessage is handled inside flush)
                    }
                    state.isThinking = false
                    state.streamingTail!.activeToolId = nil
                    state.streamingTail!.activeToolInputBuffer = ""
                }
            } else if blockType == "thinking" || blockType == "redacted_thinking" {
                // Flush any pending text first so thinking blocks land in order.
                flushPendingUpdates(for: sessionKey)
                let thinkingId = (contentBlock["id"] as? String) ?? UUID().uuidString
                updateState(sessionKey) { state in
                    state.streamingTail!.activeToolId = nil
                    state.streamingTail!.activeToolInputBuffer = ""
                    state.isThinking = true
                    // needsNewMessage: opening a new Claude turn after a tool result.
                    if state.streamingTail!.needsNewMessage {
                        if let idx = state.streamingTail!.messages.lastIndex(where: { $0.role == .assistant && $0.isStreaming }) {
                            state.streamingTail!.messages[idx].isStreaming = false
                            state.streamingTail!.messages[idx].finalizeToolCalls()
                            Self.stripNoOpText(at: idx, in: &state.streamingTail!.messages)
                        }
                        state.streamingTail!.messages.append(ChatMessage(role: .assistant, isStreaming: true))
                        state.streamingTail!.needsNewMessage = false
                    } else if state.streamingTail!.messages.last?.role != .assistant || !(state.streamingTail!.messages.last?.isStreaming ?? false) {
                        state.streamingTail!.messages.append(ChatMessage(role: .assistant, isStreaming: true))
                    }
                    state.streamingTail!.activeThinkingId = thinkingId
                    state.streamingTail!.thinkingDeltaBuffer = ""
                    state.streamingTail!.thinkingStartDate = Date()
                    if blockType == "redacted_thinking",
                       let lastIndex = state.streamingTail!.messages.indices.last,
                       state.streamingTail!.messages[lastIndex].role == .assistant {
                        state.streamingTail!.messages[lastIndex].blocks.append(.redactedThinking(id: thinkingId))
                    }
                }
            }

        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any],
                  let deltaType = delta["type"] as? String else { return }

            if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                updateState(sessionKey) { state in
                    state.isThinking = false
                    state.streamingTail!.receivedClaudeTextDelta = true
                    state.streamingTail!.textDeltaBuffer += text
                }
            } else if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String {
                updateState(sessionKey) { state in
                    state.streamingTail!.activeToolInputBuffer += partial
                }
            } else if deltaType == "thinking_delta", let text = delta["thinking"] as? String {
                updateState(sessionKey) { state in
                    state.isThinking = true
                    state.streamingTail!.thinkingDeltaBuffer += text
                }
            } else if deltaType == "signature_delta" {
                // Cryptographic signature for the thinking block — opaque, never displayed.
                return
            }

        case "content_block_stop":
            // Finalize whichever block just closed — thinking or tool_use.
            flushPendingThinking(for: sessionKey)
            updateState(sessionKey) { state in
                if let thinkingId = state.streamingTail!.activeThinkingId {
                    let duration = state.streamingTail!.thinkingStartDate.map { Date().timeIntervalSince($0) }
                    if let msgIdx = state.streamingTail!.messages.lastIndex(where: { $0.role == .assistant && $0.isStreaming }) {
                        state.streamingTail!.messages[msgIdx].finalizeThinking(blockId: thinkingId, duration: duration)
                    }
                    state.streamingTail!.activeThinkingId = nil
                    state.streamingTail!.thinkingStartDate = nil
                    state.streamingTail!.thinkingDeltaBuffer = ""
                    state.isThinking = false
                    return
                }

                guard let toolId = state.streamingTail!.activeToolId, !state.streamingTail!.activeToolInputBuffer.isEmpty else {
                    state.streamingTail!.activeToolId = nil
                    return
                }
                let buffer = state.streamingTail!.activeToolInputBuffer
                state.streamingTail!.activeToolId = nil
                state.streamingTail!.activeToolInputBuffer = ""

                guard let inputData = buffer.data(using: .utf8),
                      let parsed = try? JSONDecoder().decode([String: JSONValue].self, from: inputData) else { return }

                if let msgIdx = state.streamingTail!.messages.indices.reversed().first(where: { state.streamingTail!.messages[$0].role == .assistant && state.streamingTail!.messages[$0].isStreaming }),
                   let blockIdx = state.streamingTail!.messages[msgIdx].toolCallIndex(id: toolId) {
                    state.streamingTail!.messages[msgIdx].blocks[blockIdx].toolCall?.input = parsed
                }
            }

        default:
            break
        }
    }

    // MARK: - Cancel

    private func detachCurrentStream(in window: WindowState) {
        let key = window.currentSessionId ?? window.newSessionKey
        flushPendingUpdates(for: key)
        if !chatWindows.allObjects.contains(where: { $0 !== window && $0.currentSessionId == key }) {
            stopFlushTimer(for: key)
        }
    }

    func cancelStreaming(in window: WindowState) async {
        let key = window.currentSessionId ?? window.newSessionKey
        guard let streamID = sessionStates[key]?.activeStreamId else { return }
        sessionStates[key]?.streamTask?.cancel()
        finalizeStreamSession(for: key)
        promoteTailToCommitted(for: key)
        window.requestInputFocus = true

        codex.cancel(streamID)
        async let cancelClaude: Void = claude.cancel(streamId: streamID)
        if let projectID = window.selectedProject?.id, !window.pendingPlaceholderIds.contains(key) {
            await saveSession(sessionId: key, projectId: projectID, messages: stateForSession(key).allMessages)
        }
        await cancelClaude
    }

    private func recordStreamingDuration(for key: String) {
        guard let start = sessionStates[key]?.streamingStartDate else { return }
        let duration = Date().timeIntervalSince(start)
        updateState(key) { state in
            state.streamingStartDate = nil
            if var tail = state.streamingTail,
               let idx = tail.messages.indices.reversed().first(where: { tail.messages[$0].role == .assistant }) {
                tail.messages[idx].duration = duration
                state.streamingTail = tail
            } else if let idx = state.committedMessages.indices.reversed().first(where: { state.committedMessages[$0].role == .assistant }) {
                state.committedMessages[idx].duration = duration
            }
        }
    }

    // MARK: - Permission Response

    func respondToPermission(_ request: PermissionRequest, decision: PermissionDecision, in window: WindowState) async {
        await permission.respond(toolUseId: request.id, decision: decision)
        window.pendingPermissions.removeAll { $0.id == request.id }
    }

    // MARK: - AskUserQuestion Response

    /// Deliver the user's answer for an AskUserQuestion tool call via the PreToolUse hook.
    ///
    /// AskUserQuestion is handled like any other PreToolUse hook: the PermissionServer is
    /// holding the HTTP connection open waiting for a decision. We resolve it with `allow` +
    /// `updatedInput: {questions, answers: {questionText: selectedLabel}}` so the CLI injects
    /// the answer into the tool input and proceeds.
    func respondToAskUserQuestion(toolUseId: String, answers: [String: String], in window: WindowState) async -> Bool {
        let key = window.currentSessionId ?? window.newSessionKey
        let state = stateForSession(key)
        guard state.isStreaming, let streamID = state.activeStreamId,
              let tool = state.streamingTail?.messages.lazy.flatMap({ $0.blocks }).compactMap(\.toolCall)
                .first(where: { $0.id == toolUseId && $0.name == "AskUserQuestion" && $0.result == nil }),
              let form = AskUserQuestion(input: tool.input),
              form.questions.allSatisfy({ !(answers[$0.question] ?? "").isEmpty }) else { return false }

        var input = tool.input
        input["answers"] = .object(answers.mapValues(JSONValue.string))
        guard await permission.respondAskUserQuestion(toolUseId: toolUseId, updatedInput: .object(input)) else { return false }
        updateState(key) { state in
            guard state.activeStreamId == streamID, var tail = state.streamingTail,
                  let index = tail.messages.lastIndex(where: { $0.toolCallIndex(id: toolUseId) != nil }),
                  let block = tail.messages[index].toolCallIndex(id: toolUseId),
                  tail.messages[index].blocks[block].toolCall?.result == nil else { return }
            let summary = form.questions.compactMap { question in
                answers[question.question].map { form.questions.count == 1 ? $0 : "\(question.question) — \($0)" }
            }.joined(separator: "\n")
            tail.messages[index].setToolResult(id: toolUseId, result: summary, isError: false)
            state.streamingTail = tail
        }
        return true
    }

    // MARK: - Project Management

    func addProject(name: String, path: String, gitHubRepo: String?) async {
        guard !projects.contains(where: { $0.path == path }) else { return }
        let project = Project(name: name, path: path, gitHubRepo: gitHubRepo)
        projects.append(project)
        watchProjectDirectory(project)
        do {
            try await persistence.saveProjects(projects)
        } catch {
            logger.error("Failed to save projects: \(error.localizedDescription)")
        }
    }

    func selectProject(_ project: Project, in window: WindowState) {
        chatWindows.add(window)
        guard window.selectedProject?.id != project.id else { return }

        withAnimation(nil) {
            startNewChat(in: window, selecting: project)
            let otherSessions = Set(chatWindows.allObjects.filter { $0 !== window }.map { $0.currentSessionId ?? $0.newSessionKey })
            sessionStates = sessionStates.filter { $0.value.isStreaming || otherSessions.contains($0.key) }
            lastCommittedReloadKey = lastCommittedReloadKey.filter { sessionStates[$0.key] != nil }
        }

        UserDefaults.standard.set(project.id.uuidString, forKey: "selectedProjectId")

        // Refresh session history in the background
        Task { [weak self] in
            guard let self, window.selectedProject?.id == project.id else { return }
            await reloadSessionSummaries(for: project)
        }
    }

    func addProjectFromFolder(_ url: URL, in window: WindowState) async {
        let isGitRepo = FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
        let gitHubRepo = isGitRepo ? detectGitHubRepo(at: url.path) : nil
        await addAndSelectProject(name: url.lastPathComponent, path: url.path, gitHubRepo: gitHubRepo, in: window)
    }

    private nonisolated func detectGitHubRepo(at path: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["remote", "get-url", "origin"]
        process.currentDirectoryURL = URL(fileURLWithPath: path)

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }

        guard process.terminationStatus == 0 else { return nil }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let urlString = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !urlString.isEmpty else { return nil }

        return parseGitHubOwnerRepo(from: urlString)
    }

    private func addAndSelectProject(name: String, path: String, gitHubRepo: String? = nil, in window: WindowState) async {
        if let existing = projects.first(where: { $0.path == path }) {
            selectProject(existing, in: window)
            return
        }
        await addProject(name: name, path: path, gitHubRepo: gitHubRepo)
        if let project = projects.last {
            selectProject(project, in: window)
        }
    }

    // MARK: - Session Management

    /// One-time migration: converts legacy Clarc JSON sessions to CLI-compatible jsonl files.
    /// Skips sessions whose jsonl already exists in ~/.claude/projects/{enc(cwd)}/.
    /// Renames successfully converted .json → .json.migrated so they are not re-processed.
    private func migrateLegacySessions(_ legacySummaries: [ChatSession.Summary]) async {
        guard !legacySummaries.isEmpty else { return }

        let projectsSnapshot = await MainActor.run { self.projects }
        let projectMap = Dictionary(uniqueKeysWithValues: projectsSnapshot.map { ($0.id, $0) })

        let fm = FileManager.default
        var cwdDirCache: [String: URL] = [:]

        for summary in legacySummaries {
            guard let project = projectMap[summary.projectId] else { continue }
            let cwd = project.path

            if cwdDirCache[cwd] == nil {
                cwdDirCache[cwd] = await cliStore.directory(forCwd: cwd)
            }
            let destDir = cwdDirCache[cwd]!
            let destURL = destDir.appendingPathComponent("\(summary.id).jsonl")
            guard !fm.fileExists(atPath: destURL.path) else { continue }

            guard let session = persistence.loadLegacySessionSync(projectId: summary.projectId, sessionId: summary.id) else { continue }

            do {
                let jsonlData = try LegacyMigrator.toJSONL(session: session, cwd: cwd)
                try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
                try jsonlData.write(to: destURL, options: .atomic)

                await metaStore.save(
                    sessionId: summary.id,
                    meta: SessionMetaStore.Meta(
                        title: summary.title == ChatSession.defaultTitle ? nil : summary.title,
                        isPinned: summary.isPinned,
                        isCompleted: summary.isCompleted,
                        model: summary.model,
                        effort: summary.effort,
                        permissionMode: summary.permissionMode,
                        updatedAt: summary.updatedAt
                    )
                )

                let sourceURL = persistence.legacySessionURL(projectId: summary.projectId, sessionId: summary.id)
                let migratedURL = sourceURL.deletingPathExtension().appendingPathExtension("json.migrated")
                try fm.moveItem(at: sourceURL, to: migratedURL)
                logger.info("Migrated legacy session \(summary.id, privacy: .public) to CLI jsonl")
            } catch {
                logger.error("Failed to migrate session \(summary.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// CLI-backed summaries for one project, with any not-yet-migrated legacy sessions merged in.
    /// CLI wins on duplicate id. Legacy sessions disappear once migrated to jsonl.
    private func mergedSummaries(for project: Project) async -> [ChatSession.Summary] {
        async let legacy = persistence.loadLegacySessions(for: project.id)
        async let cli = cliStore.loadSummaries(cwd: project.path, projectId: project.id)
        let (cliResult, legacyResult) = await (cli, legacy)
        return mergeSummaries(cli: cliResult, local: legacyResult)
    }

    /// CLI-backed summaries across all projects, with any not-yet-migrated legacy sessions merged in.
    private func mergedSummariesAcrossProjects() async -> [ChatSession.Summary] {
        let snapshot = projects
        async let legacyAcrossAll = persistence.loadLegacySessions(for: snapshot.map(\.id))
        async let metaCache = cliStore.loadMetaCache()
        let (legacy, meta) = await (legacyAcrossAll, metaCache)

        let cli: [ChatSession.Summary] = await withTaskGroup(of: [ChatSession.Summary].self) { group in
            for project in snapshot {
                group.addTask {
                    await self.cliStore.loadSummaries(cwd: project.path, projectId: project.id, metaCache: meta)
                }
            }
            var collected: [ChatSession.Summary] = []
            for await batch in group { collected.append(contentsOf: batch) }
            return collected
        }

        return mergeSummaries(cli: cli, local: legacy)
    }

    private func mergeSummaries(cli: [ChatSession.Summary], local: [ChatSession.Summary]) -> [ChatSession.Summary] {
        let mixedIDs = Set(local.filter { $0.origin == .mixed }.flatMap { [$0.id] + ($0.managedClaudeIDs ?? []) })
        let cliIDs = Set(cli.map(\.id))
        return (cli.filter { !mixedIDs.contains($0.id) } + local.filter { !cliIDs.contains($0.id) || $0.origin == .mixed })
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Load/refresh the project's session list into allSessionSummaries.
    ///
    /// A project is always entered on a new chat. The previous session is not restored: the
    /// sidebar lists chats by recency and may hide it behind a filter (e.g. completed chats), and
    /// restoring it after the slow summary scan could override a choice made in the meantime.
    func loadSessionHistory(in window: WindowState) async {
        guard let project = window.selectedProject else { return }
        await reloadSessionSummaries(for: project)
    }

    /// Window-independent reload — used by the FS watcher when the CLI (or
    /// another process) modifies a project's jsonl directory out-of-band.
    /// Bails without touching `allSessionSummaries` if the disk view matches
    /// the in-memory slice; otherwise SwiftUI would re-render on every
    /// self-write event.
    private func reloadSessionSummaries(for project: Project) async {
        let loaded = await mergedSummaries(for: project)

        // The sidecar fields (pin/complete/model/effort/permissionMode) are
        // owned solely by Clarc, so for a session already in memory the
        // in-memory value is never staler than disk. This reload only exists to
        // pick up CLI-side jsonl changes, so carry those Clarc-owned fields over
        // from memory — otherwise a watcher reload that races a just-issued
        // toggle (e.g. mark-complete) re-reads the sidecar before its write has
        // flushed and clobbers the correct in-memory state with stale disk data.
        let inMemory = Dictionary(
            allSessionSummaries.lazy.map { ($0.id, $0) },
            uniquingKeysWith: { current, _ in current }
        )
        let summaries = loaded.map { summary -> ChatSession.Summary in
            guard let mem = inMemory[summary.id] else { return summary }
            var merged = summary
            if mem.origin == .mixed { merged.origin = .mixed }
            merged.isPinned = mem.isPinned
            merged.isCompleted = mem.isCompleted
            merged.model = mem.model
            merged.effort = mem.effort
            merged.permissionMode = mem.permissionMode
            // Status-bar stats are written eagerly to allSessionSummaries (in
            // releaseOutgoingSession) before the async disk save completes. A
            // watcher reload that races that save would overwrite the in-memory
            // value with stale disk data. Prefer the larger/set in-memory value.
            merged.totalDurationMs = [mem.totalDurationMs, merged.totalDurationMs].compactMap { $0 }.max()
            merged.contextPercent = mem.contextPercent ?? merged.contextPercent
            return merged
        }

        let existing = allSessionSummaries
            .filter { $0.projectId == project.id }
            .sorted { $0.updatedAt > $1.updatedAt }
        if existing == summaries { return }
        allSessionSummaries.removeAll { $0.projectId == project.id }
        allSessionSummaries.append(contentsOf: summaries)
    }

    // MARK: - CLI directory watch

    /// Subscribe to filesystem changes in a project's CLI jsonl directory.
    /// Idempotent — safe to call repeatedly. Silent no-op if the directory
    /// hasn't been created yet; `send()` re-attempts after that point.
    private func watchProjectDirectory(_ project: Project) {
        let projectId = project.id
        let cwd = project.path
        Task { [weak self] in
            guard let self else { return }
            // cliStore.directory consults the cwd-index that survives the
            // lossy slash/dot encoding — required for cwds containing dots.
            let dir = await self.cliStore.directory(forCwd: cwd)
            await self.directoryWatcher.watch(url: dir) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          let p = self.projects.first(where: { $0.id == projectId }) else { return }
                    await self.reloadSessionSummaries(for: p)
                    self.reloadActiveSessionsForProject(projectId: projectId, cwd: cwd)
                }
            }
        }
    }

    private func reloadActiveSessionsForProject(projectId: UUID, cwd: String) {
        // Only reload sessions actually loaded into memory (a window has touched them).
        for (sid, state) in sessionStates {
            guard !state.isStreaming else { continue }
            guard let summary = allSessionSummaries.first(where: { $0.id == sid }),
                  summary.projectId == projectId else { continue }
            reloadCommittedFromDisk(sessionId: sid, projectId: projectId, cwd: cwd)
        }
    }

    private func unwatchProjectDirectory(_ project: Project) {
        let cwd = project.path
        Task { [weak self] in
            guard let self else { return }
            let dir = await self.cliStore.directory(forCwd: cwd)
            await self.directoryWatcher.unwatch(url: dir)
        }
    }

    private func switchToSession(_ session: ChatSession, messages loadedMessages: [ChatMessage]? = nil, in window: WindowState) {
        window.selectionEpoch &+= 1
        saveDraft(in: window)
        saveQueue(in: window)

        if isStreaming(in: window) {
            detachCurrentStream(in: window)
        }

        let outgoingId = window.currentSessionId

        if sessionStates[session.id] == nil {
            var state = SessionStreamState()
            state.model = session.model
            state.effort = session.effort
            state.permissionMode = session.permissionMode
            // Restore persisted status-bar stats so they show immediately on open,
            // before any new response. The context % falls through to the CLI
            // fetch below only when it was never persisted.
            state.lastTurnContextUsedPercentage = session.contextPercent
            state.durationMs = session.totalDurationMs ?? 0
            if let msgs = loadedMessages {
                state.committedMessages = cleanLoadedMessages(msgs, origin: session.origin)
            }
            sessionStates[session.id] = state
            // Stale reload cache would cause reloadCommittedFromDisk to skip parsing when messages are empty.
            lastCommittedReloadKey.removeValue(forKey: session.id)
        } else {
            if var state = sessionStates[session.id] {
                if state.model == nil { state.model = session.model }
                if state.effort == nil { state.effort = session.effort }
                if state.permissionMode == nil { state.permissionMode = session.permissionMode }
                sessionStates[session.id] = state
            }
        }

        // Always reload from disk — disk is the source of truth.
        // reloadCommittedFromDisk is a no-op when the session is actively streaming.
        if let project = window.selectedProject {
            reloadCommittedFromDisk(sessionId: session.id, projectId: project.id, cwd: project.path)
        }

        if sessionStates[session.id]?.isStreaming == true {
            flushPendingUpdates(for: session.id)
        }

        window.currentSessionId = session.id

        // The context % lives only in memory, so a session opened from history
        // shows no value until its next response. Fetch it once on switch (CLI
        // resume) so the status bar fills in immediately, mirroring the
        // post-response path. Skip empty placeholders and legacy sessions, which
        // have nothing to resume.
        if session.origin == .cliBacked,
           !window.pendingPlaceholderIds.contains(session.id),
           sessionStates[session.id]?.lastTurnContextUsedPercentage == nil,
           sessionStates[session.id]?.isStreaming == false,
           let cwd = window.selectedProject?.path, pendingHistoryContext.insert(session.id).inserted {
            let sid = session.id
            Task { [weak self] in
                guard let self else { return }
                defer { pendingHistoryContext.remove(sid) }
                if let pct = await self.claude.fetchContextPercentage(sessionId: sid, cwd: cwd),
                   let index = allSessionSummaries.firstIndex(where: { $0.id == sid }),
                   allSessionSummaries[index].contextPercent == nil,
                   sessionStates[sid]?.lastTurnContextUsedPercentage == nil {
                    allSessionSummaries[index].contextPercent = pct
                    self.sessionStates[sid]?.lastTurnContextUsedPercentage = pct
                    await self.persistence.updateContextPercent(sessionId: sid, percent: pct)
                }
            }
        }

        window.sessionModel = sessionStates[session.id]?.model ?? session.model ?? (selectedModel.hasPrefix(CodexService.prefix) ? "default" : selectedModel)
        window.sessionEffort = sessionStates[session.id]?.effort ?? session.effort
        window.sessionPermissionMode = sessionStates[session.id]?.permissionMode ?? session.permissionMode
        window.inputText = window.draftTexts[session.id] ?? ""
        window.attachments = window.draftAttachments[session.id] ?? []
        window.messageQueue = window.draftQueues[session.id] ?? []

        releaseOutgoingSession(outgoingId, excluding: session.id, in: window)

        if sessionStates[session.id]?.isStreaming == true {
            startFlushTimer(for: session.id)
        }
    }

    private func releaseOutgoingSession(_ outgoingId: String?, excluding newId: String? = nil, in window: WindowState) {
        guard let outgoingId,
              outgoingId != newId,
              !(sessionStates[outgoingId]?.isStreaming ?? false) else { return }
        let outgoingState = sessionStates[outgoingId]
        let outgoingMessages = outgoingState?.allMessages ?? []

        // Eagerly update the in-memory summary so navigating back to this session
        // before the async save completes still shows the correct stats.
        if let state = outgoingState,
           let idx = allSessionSummaries.firstIndex(where: { $0.id == outgoingId }) {
            var s = allSessionSummaries[idx]
            if state.durationMs > 0 {
                s.totalDurationMs = [state.durationMs, s.totalDurationMs].compactMap { $0 }.max()
            }
            if let pct = state.lastTurnContextUsedPercentage {
                s.contextPercent = pct
            }
            if allSessionSummaries[idx] != s { allSessionSummaries[idx] = s }
        }

        let outgoingProject = window.selectedProject
        Task { [weak self] in
            guard let self else { return }
            if !outgoingMessages.isEmpty, let project = outgoingProject {
                let existing = allSessionSummaries.first(where: { $0.id == outgoingId })
                let title = existing?.title ?? "Session"
                // Carry over the Clarc-owned sidecar fields and status-bar stats so
                // leaving a session doesn't clobber them — saveSession overwrites the
                // whole meta file, so omitting these would persist nil and wipe the
                // cumulative duration / context % on the next reload.
                let outgoing = ChatSession(
                    id: outgoingId,
                    projectId: project.id,
                    title: title,
                    messages: outgoingMessages,
                    createdAt: existing?.createdAt ?? outgoingMessages.first?.timestamp ?? Date(),
                    updatedAt: lastResponseDate(from: outgoingMessages),
                    isPinned: existing?.isPinned ?? false,
                    isCompleted: existing?.isCompleted ?? false,
                    model: outgoingState?.model ?? existing?.model,
                    effort: outgoingState?.effort ?? existing?.effort,
                    permissionMode: outgoingState?.permissionMode ?? existing?.permissionMode,
                    origin: existing?.origin ?? .cliBacked,
                    contextPercent: outgoingState?.lastTurnContextUsedPercentage ?? existing?.contextPercent,
                    totalDurationMs: [outgoingState?.durationMs, existing?.totalDurationMs].compactMap { $0 }.max()
                )
                do { try await persistence.saveSession(outgoing) }
                catch { logger.error("Failed to save outgoing session: \(error.localizedDescription)") }
            }
            if window.currentSessionId != outgoingId,
               !chatWindows.allObjects.contains(where: { $0.currentSessionId == outgoingId }),
               sessionStates[outgoingId]?.isStreaming != true {
                sessionStates.removeValue(forKey: outgoingId)
                lastCommittedReloadKey.removeValue(forKey: outgoingId)
            }
        }
    }

    private func didSwitchToSession(_ session: ChatSession) async {
        if let index = projects.firstIndex(where: { $0.id == session.projectId }) {
            projects[index].lastSessionId = session.id
            do {
                try await persistence.saveProjects(projects)
            } catch {
                logger.error("Failed to save projects: \(error.localizedDescription)")
            }
        }
    }

    func resumeSession(_ session: ChatSession, in window: WindowState) async {
        switchToSession(session, in: window)
        await didSwitchToSession(session)
    }

    // MARK: - GitHub

    func loginToGitHub() async throws -> DeviceCodeResponse {
        try await github.startDeviceFlow()
    }

    func completeGitHubLogin(deviceCode: String, interval: Int) async throws {
        _ = try await github.pollForToken(deviceCode: deviceCode, interval: interval)

        let user = try await github.fetchUser()
        gitHubUser = user
        isLoggedIn = true
        onboardingCompleted = true
        UserDefaults.standard.set(true, forKey: "onboardingCompleted")

        do { try await persistence.saveGitHubUser(user) }
        catch { logger.error("Failed to cache GitHub user: \(error.localizedDescription)") }

        do {
            let publicKey = try await github.setupSSH()
            try await github.registerSSHKey(publicKey)
        } catch {
            logger.warning("SSH setup failed: \(error.localizedDescription)")
        }
    }

    func skipGitHubLogin() {
        onboardingCompleted = true
        UserDefaults.standard.set(true, forKey: "onboardingCompleted")
    }

    var isFetchingRepos = false

    func fetchRepos() async {
        isFetchingRepos = true
        defer { isFetchingRepos = false }
        do { repos = try await github.fetchRepos() }
        catch { logger.error("Failed to fetch repos: \(error.localizedDescription)") }
    }

    func cloneAndAddProject(_ repo: GitHubRepo, in window: WindowState) async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let clonePath = "\(home)/Clarc/\(repo.name)"
        let parentDir = "\(home)/Clarc"
        let fm = FileManager.default
        if !fm.fileExists(atPath: parentDir) {
            try fm.createDirectory(atPath: parentDir, withIntermediateDirectories: true)
        }
        try await github.cloneRepo(repo, to: clonePath)
        await addAndSelectProject(name: repo.name, path: clonePath, gitHubRepo: repo.fullName, in: window)
    }

    // MARK: - View Convenience API

    func startNewChat(in window: WindowState, selecting project: Project? = nil) {
        window.selectionEpoch &+= 1
        window.cancelSessionSwitchTask()
        if isStreaming(in: window) { detachCurrentStream(in: window) }
        saveDraft(in: window)
        saveQueue(in: window)
        releaseOutgoingSession(window.currentSessionId, in: window)
        if let project { window.selectedProject = project }
        window.currentSessionId = nil
        window.sessionModel = window.selectedProject.flatMap { UserDefaults.standard.string(forKey: "projectModel-" + $0.id.uuidString) }
        window.sessionEffort = nil
        window.sessionPermissionMode = nil
        sessionStates.removeValue(forKey: window.newSessionKey)
        lastCommittedReloadKey.removeValue(forKey: window.newSessionKey)
        window.inputText = window.draftTexts[window.draftKey] ?? ""
        window.attachments = window.draftAttachments[window.draftKey] ?? []
        window.messageQueue = window.draftQueues[window.draftKey] ?? []
        window.requestInputFocus = true
    }

    func renameSession(_ session: ChatSession, to newTitle: String) async {
        if let si = allSessionSummaries.firstIndex(where: { $0.id == session.id }) {
            allSessionSummaries[si].title = newTitle
        }
        await updateSessionMetadata(session, persistTitle: true) { $0.title = newTitle }
    }

    func togglePinSession(_ session: ChatSession) async {
        guard let si = allSessionSummaries.firstIndex(where: { $0.id == session.id }) else { return }
        allSessionSummaries[si].isPinned.toggle()
        let newIsPinned = allSessionSummaries[si].isPinned
        await updateSessionMetadata(session) { $0.isPinned = newIsPinned }
    }

    func toggleCompleteSession(id: String) async {
        guard let si = allSessionSummaries.firstIndex(where: { $0.id == id }) else { return }
        allSessionSummaries[si].isCompleted.toggle()
        let updated = allSessionSummaries[si]
        await updateSessionMetadata(updated.makeSession()) { $0.isCompleted = updated.isCompleted }
    }

    /// Persist a metadata-only edit (title, pin, etc.) routing by session
    /// origin. cliBacked sessions go to the sidecar; legacy sessions need the
    /// full message log to be re-saved alongside the change.
    /// `persistTitle` should be true only for explicit user renames; pin and
    /// other non-title edits leave the sidecar title untouched so it stays
    /// in sync with the CLI's first-message-derived label.
    private func updateSessionMetadata(
        _ session: ChatSession,
        persistTitle: Bool = false,
        mutate: (inout ChatSession) -> Void
    ) async {
        let summary = allSessionSummaries.first(where: { $0.id == session.id }) ?? session.summary
        var updated: ChatSession = switch summary.origin {
        case .cliBacked:
            summary.makeSession()
        case .legacyClarc, .codex, .mixed:
            persistence.loadLegacySessionSync(projectId: session.projectId, sessionId: session.id) ?? session
        }
        mutate(&updated)
        do { try await persistence.saveSession(updated, persistTitle: persistTitle) }
        catch { logger.error("Failed to save session metadata: \(error.localizedDescription)") }
    }

    func renameProject(_ project: Project, to newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        projects[index].name = trimmed
        do {
            try await persistence.saveProjects(projects)
        } catch {
            logger.error("Failed to save projects after rename: \(error.localizedDescription)")
        }
    }

    func deleteProject(_ project: Project, in window: WindowState) async {
        // Switch away if the deleted project is currently selected
        if window.selectedProject?.id == project.id {
            let next = projects.first(where: { $0.id != project.id })
            if let next {
                selectProject(next, in: window)
            } else {
                window.selectedProject = nil
                window.currentSessionId = nil
            }
        }

        // Remove all in-memory session summaries for this project
        allSessionSummaries.removeAll { $0.projectId == project.id }

        unwatchProjectDirectory(project)

        // Remove from projects list and persist
        projects.removeAll { $0.id == project.id }
        do {
            try await persistence.saveProjects(projects)
        } catch {
            logger.error("Failed to save projects after deletion: \(error.localizedDescription)")
        }
    }

    func deleteSession(_ session: ChatSession, in window: WindowState) async {
        if window.currentSessionId == session.id {
            detachCurrentStream(in: window)
            startNewChat(in: window)
        }
        let origin = allSessionSummaries.first(where: { $0.id == session.id })?.origin ?? session.origin
        let cwd = projects.first(where: { $0.id == session.projectId })?.path
        do {
            try await persistence.deleteSession(projectId: session.projectId, sessionId: session.id, origin: origin, cwd: cwd)
        } catch {
            logger.error("Failed to delete session: \(error.localizedDescription)")
        }
        allSessionSummaries.removeAll { $0.id == session.id }
        sessionStates.removeValue(forKey: session.id)
        lastCommittedReloadKey.removeValue(forKey: session.id)
    }

    func deleteAllSessions(projectId: UUID? = nil, in window: WindowState) async {
        let toDelete: [ChatSession.Summary]
        if let projectId {
            toDelete = allSessionSummaries.filter { $0.projectId == projectId }
        } else {
            toDelete = allSessionSummaries
        }
        let ids = Set(toDelete.map(\.id))

        // Only disrupt the current window's stream if its session is actually
        // being deleted — otherwise a project-scoped delete would clobber an
        // unrelated streaming session.
        if let currentId = window.currentSessionId, ids.contains(currentId) {
            detachCurrentStream(in: window)
            startNewChat(in: window)
        }

        for summary in toDelete {
            let cwd = projects.first(where: { $0.id == summary.projectId })?.path
            do {
                try await persistence.deleteSession(
                    projectId: summary.projectId,
                    sessionId: summary.id,
                    origin: summary.origin,
                    cwd: cwd
                )
            } catch {
                logger.error("Failed to delete session \(summary.id): \(error.localizedDescription)")
            }
        }

        allSessionSummaries.removeAll { ids.contains($0.id) }
        for id in ids {
            sessionStates.removeValue(forKey: id)
            lastCommittedReloadKey.removeValue(forKey: id)
        }
    }

    func selectSession(id: String, in window: WindowState) {
        guard let summary = allSessionSummaries.first(where: { $0.id == id }) else { return }
        if summary.projectId != window.selectedProject?.id {
            guard let project = projects.first(where: { $0.id == summary.projectId }) else { return }
            selectProject(project, in: window)
        }

        if window.currentSessionId == id, let state = sessionStates[id] {
            if !state.isStreaming, state.committedMessages.isEmpty, let project = window.selectedProject {
                reloadCommittedFromDisk(sessionId: id, projectId: project.id, cwd: project.path)
            }
            window.requestInputFocus = true
            return
        }

        window.cancelSessionSwitchTask()
        let session = summary.makeSession()
        switchToSession(session, in: window)
        window.requestInputFocus = true
        window.setSessionSwitchTask(Task {
            guard !Task.isCancelled else { return }
            await didSwitchToSession(session)
        })
    }

    func addProject(_ project: Project) {
        guard !projects.contains(where: { $0.path == project.path }) else { return }
        projects.append(project)
        watchProjectDirectory(project)
        Task {
            do { try await persistence.saveProjects(projects) }
            catch { logger.error("Failed to save projects: \(error.localizedDescription)") }
        }
    }

    // MARK: - Attachment Management

    func addAttachment(_ attachment: Attachment, in window: WindowState) {
        window.attachments.append(attachment)
    }

    func removeAttachment(_ id: UUID, in window: WindowState) {
        window.attachments.removeAll { $0.id == id }
    }

    private func buildPromptWithAttachments(_ text: String, attachments: [Attachment]) -> String {
        guard !attachments.isEmpty else { return text }
        let attachmentLines = attachments.map(\.promptContext).joined(separator: "\n")
        let userText = text.isEmpty ? "See attached files" : text
        return "\(attachmentLines)\n\n\(userText)"
    }

    // MARK: - Private Helpers

    /// Extract the last response time from the message list. Based on the last assistant message; falls back to the last message, then current time.
    private func lastResponseDate(from messages: [ChatMessage]) -> Date {
        messages.last(where: { $0.role == .assistant })?.timestamp
            ?? messages.last?.timestamp
            ?? Date()
    }

    nonisolated func cleanLoadedMessages(_ raw: [ChatMessage], origin: SessionOrigin? = nil) -> [ChatMessage] {
        var seenBoundaryIDs = Set<UUID>()
        var previousWasBoundary = false
        return raw.compactMap { message in
            var msg = message
            if msg.role == .assistant, msg.responseProvider == nil, let origin, origin != .mixed {
                msg.responseProvider = ChatProvider(usesCodex: origin == .codex)
            }
            msg.isStreaming = false
            if msg.blocks.isEmpty && msg.role == .assistant { return nil }
            if msg.isCompactBoundary && (!seenBoundaryIDs.insert(msg.id).inserted || previousWasBoundary) { return nil }
            previousWasBoundary = msg.isCompactBoundary
            return msg
        }
    }

    /// Build the routing summary for `persistence.loadFullSession`. Falls back
    /// to a synthesized `.cliBacked` summary when the session hasn't been
    /// indexed yet (e.g. brand-new session whose `.result` arrived before the
    /// summary list refresh).
    private func summaryFor(sessionId: String, projectId: UUID) -> ChatSession.Summary {
        allSessionSummaries.first(where: { $0.id == sessionId })
            ?? ChatSession.Summary(
                id: sessionId, projectId: projectId, title: "",
                createdAt: Date(), updatedAt: Date(), isPinned: false,
                origin: .cliBacked
            )
    }

    /// Reloads committed messages from the CLI's jsonl, unconditionally replacing
    /// `committedMessages`. Skipped only when the session is actively streaming
    /// (tail holds the in-progress turn). Safe to call from any trigger.
    private func reloadCommittedFromDisk(sessionId: String, projectId: UUID, cwd: String) {
        guard sessionStates[sessionId]?.isStreaming == false else { return }
        let summary = summaryFor(sessionId: sessionId, projectId: projectId)
        let lastKey = lastCommittedReloadKey[sessionId]
        let priorTail = sessionStates[sessionId]?.committedMessages.last

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            let url = summary.origin == .cliBacked
                ? await self.cliStore.directory(forCwd: cwd).appendingPathComponent(sessionId + ".jsonl")
                : self.persistence.legacySessionURL(projectId: projectId, sessionId: sessionId)
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let currentSize: UInt64? = (attrs?[.size] as? Int).flatMap(UInt64.init(exactly:))
            let currentMtime = attrs?[.modificationDate] as? Date

            // Skip parse only when file is byte-for-byte unchanged (size AND mtime match).
            // Any change — including shrink — triggers a fresh parse.
            if let lastKey, let currentSize, let currentMtime,
               ReloadCacheKey(size: currentSize, mtime: currentMtime) == lastKey {
                return
            }

            guard let full = await self.persistence.loadFullSession(summary: summary, cwd: cwd) else { return }
            let cleaned = self.cleanLoadedMessages(full.messages, origin: full.origin)
            await MainActor.run {
                guard var state = self.sessionStates[sessionId],
                      (summary.origin != .mixed || state.committedMessages.last == priorTail),
                      self.summaryFor(sessionId: sessionId, projectId: projectId).origin == summary.origin,
                      !state.isStreaming else { return }
                if let currentSize, let currentMtime {
                    self.lastCommittedReloadKey[sessionId] = ReloadCacheKey(size: currentSize, mtime: currentMtime)
                }
                // Common no-op reload (disk unchanged from what we show): skip the
                // reconcile + rebuild entirely.
                guard cleaned != state.committedMessages else { return }
                // Disk owns the content; carry over the prior render's ids so a
                // live stream's random ids don't get swapped for CLI-derived ones,
                // which would re-key every row and flicker the chat.
                let reconciled = summary.origin == .mixed ? cleaned
                    : ChatMessage.reconcilingIdentity(cleaned, from: state.committedMessages)
                guard reconciled != state.committedMessages else { return }
                state.committedMessages = reconciled
                self.sessionStates[sessionId] = state
            }
            if summary.origin == .mixed {
                await self.reconcileLastMixedTurn(sessionId, projectID: projectId, cwd: cwd)
            }
        }
    }

    private func saveCurrentSession(in window: WindowState) async {
        guard let project = window.selectedProject,
              let sessionId = window.currentSessionId else { return }
        await saveSession(
            sessionId: sessionId,
            projectId: project.id,
            messages: stateForSession(sessionId).allMessages
        )
    }

    @discardableResult
    private func saveSession(sessionId: String, projectId: UUID, messages: [ChatMessage]) async -> Bool {
        guard !messages.isEmpty else { return false }

        let existing = allSessionSummaries.first(where: { $0.id == sessionId })

        // Preserve the existing title (which may have been renamed by the user).
        // Only auto-generate a title when no summary exists yet for this session.
        let title: String
        if let existing, !existing.title.isEmpty {
            title = existing.title
        } else {
            let firstUserContent = messages.first(where: { $0.role == .user })?.content
            title = firstUserContent.map { $0.count > 50 ? String($0.prefix(50)) + "..." : $0 } ?? "New Session"
        }

        let sessionModel = sessionStates[sessionId]?.model
        let sessionEffort = sessionStates[sessionId]?.effort
        let sessionPermissionMode = sessionStates[sessionId]?.permissionMode
        let origin = existing?.origin ?? (sessionModel?.hasPrefix(CodexService.prefix) == true ? .codex : .cliBacked)
        let isCompleted = existing?.isCompleted ?? false
        // Persist the status-bar stats so they survive session switches and app
        // restarts. The context % may still be nil here (it arrives async after a
        // response) and is patched in separately via updateContextPercent.
        let contextPercent = sessionStates[sessionId]?.lastTurnContextUsedPercentage ?? existing?.contextPercent
        // Cumulative duration grows monotonically across a session. The in-memory
        // state.durationMs can transiently read 0 — e.g. right after a session switch
        // recreates the stream state, or before a restored value lands — and a save in
        // that window must not clobber the larger persisted total. Take the max of the
        // live value and the previously persisted summary value.
        let totalDurationMs = [sessionStates[sessionId]?.durationMs, existing?.totalDurationMs]
            .compactMap { $0 }
            .max()
        let session = ChatSession(id: sessionId, projectId: projectId, title: title, messages: messages, updatedAt: lastResponseDate(from: messages), isPinned: existing?.isPinned ?? false, isCompleted: isCompleted, model: sessionModel, effort: sessionEffort, permissionMode: sessionPermissionMode, origin: origin, contextPercent: contextPercent, totalDurationMs: totalDurationMs)

        do {
            try await persistence.saveSession(session)
        } catch {
            logger.error("Failed to save session \(sessionId): \(error.localizedDescription)")
            return false
        }

        // Update allSessionSummaries — skipped while streaming (updated only once after completion)
        let isCurrentlyStreaming = sessionStates[sessionId]?.isStreaming ?? false
        if !isCurrentlyStreaming {
            let summary = session.summary
            withAnimation(nil) {
                while allSessionSummaries.filter({ $0.id == sessionId }).count > 1,
                      let lastIdx = allSessionSummaries.lastIndex(where: { $0.id == sessionId }) {
                    allSessionSummaries.remove(at: lastIdx)
                }
                if let index = allSessionSummaries.firstIndex(where: { $0.id == sessionId }) {
                    allSessionSummaries[index] = summary
                } else {
                    allSessionSummaries.insert(summary, at: 0)
                }
            }
        }

        // Update the project's lastSessionId
        if let index = projects.firstIndex(where: { $0.id == projectId }) {
            projects[index].lastSessionId = sessionId
            do {
                try await persistence.saveProjects(projects)
            } catch {
                logger.error("Failed to save projects: \(error.localizedDescription)")
            }
        }
        return true
    }

    private func saveDraft(in window: WindowState) {
        let key = window.draftKey
        window.draftAttachments[key] = window.attachments.isEmpty ? nil : window.attachments
        let trimmed = window.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { window.draftTexts.removeValue(forKey: key) }
        else { window.draftTexts[key] = window.inputText }
    }

    private func saveQueue(in window: WindowState) {
        let key = window.draftKey
        if window.messageQueue.isEmpty { window.draftQueues.removeValue(forKey: key) }
        else { window.draftQueues[key] = window.messageQueue }
    }

    /// Move persisted draft state (message queue, input draft) when a stream's key
    /// changes from a pending/temp id to the real CLI session id. Queued messages
    /// saved under the old key would otherwise be orphaned — invisible when the user
    /// returns to the session and skipped by background queue processing. The live
    /// foreground queue lives in `window.messageQueue`, so only `draftQueues` and
    /// `draftTexts` need to follow the key.
    private func migrateDraftState(from old: String, to new: String, in window: WindowState) {
        guard old != new else { return }
        if let attachments = window.draftAttachments.removeValue(forKey: old) {
            window.draftAttachments[new] = attachments
        }
        if let queue = window.draftQueues.removeValue(forKey: old) {
            window.draftQueues[new] = queue
        }
        if let text = window.draftTexts.removeValue(forKey: old) {
            window.draftTexts[new] = text
        }
    }

    /// Sends the next queued message for a background session (one the window is not currently displaying).
    /// Foreground session queues are handled by InputBarView via the isStreaming onChange handler.
    private func processBackgroundQueue(
        for sessionKey: String,
        projectId: UUID,
        cwd: String,
        in window: WindowState
    ) async {
        guard sessionStates[sessionKey]?.isStreaming != true else { return }
        guard var queue = window.draftQueues[sessionKey], !queue.isEmpty else { return }
        let next = queue.removeFirst()
        if queue.isEmpty { window.draftQueues.removeValue(forKey: sessionKey) }
        else { window.draftQueues[sessionKey] = queue }

        let (resolvedAttachments, tempFilePaths) = AttachmentFactory.resolvingClipboardImages(next.attachments)
        let prompt = buildPromptWithAttachments(next.text, attachments: resolvedAttachments)
        let displayText = next.text
        let streamId = UUID()

        let model = sessionStates[sessionKey]?.model ?? selectedModel
        let mixed = prepareMixedSession(sessionKey, model: model)
        let nativeID = mixed ? nil : sessionKey

        updateState(sessionKey) { state in
            state.committedMessages.append(ChatMessage(role: .user, content: displayText, attachments: resolvedAttachments))
            state.isStreaming = true
            state.activeStreamId = streamId
            state.streamingStartDate = Date()
            state.streamingTail = StreamingTail(provider: provider(for: model))
        }

        let effort = sessionStates[sessionKey]?.effort ?? defaultEffort(for: model)
        let currentPermissionMode = sessionStates[sessionKey]?.permissionMode ?? defaultPermissionMode(for: model)
        let hookSettingsPath = await prepareClaudeHooks(model: model, sessionID: nativeID, cwd: cwd,
                                                        mode: currentPermissionMode, effort: effort)
        let task = Task { [weak self, window] in
            guard let self else { return }
            await self.processStream(
                streamId: streamId,
                prompt: prompt,
                cwd: cwd,
                mixed: mixed,
                cliSessionId: nativeID,
                internalSessionKey: sessionKey,
                model: model,
                images: resolvedAttachments.filter { $0.type == .image }.map(\.path),
                effort: effort,
                hookSettingsPath: hookSettingsPath,
                permissionMode: currentPermissionMode,
                projectId: projectId,
                window: window
            )
            for path in tempFilePaths { try? FileManager.default.removeItem(atPath: path) }
        }
        sessionStates[sessionKey]?.streamTask = task
    }

    private func handleError(_ error: Error, in window: WindowState) {
        logger.error("AppState error: \(error.localizedDescription)")
        addErrorMessage(error.localizedDescription, in: window)
    }

    private func addErrorMessage(_ text: String, in window: WindowState) {
        let key = window.currentSessionId ?? window.newSessionKey
        let msg = ChatMessage(role: .assistant, content: text, isError: true)
        updateState(key) { $0.localAddendum.append(msg) }
    }

    // MARK: - Claude Settings Reader

    private nonisolated static func readPermissionModeFromSettings() -> PermissionMode {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
        if let data = try? Data(contentsOf: url),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let permissions = json["permissions"] as? [String: Any],
           let mode = permissions["defaultMode"] as? String,
           let parsed = PermissionMode(rawValue: mode) {
            return parsed
        }
        if let saved = UserDefaults.standard.string(forKey: "selectedPermissionMode"),
           let parsed = PermissionMode(rawValue: saved) {
            return parsed
        }
        return .default
    }
}

// MARK: - App Errors

private enum AppError: LocalizedError {
    case noProjectSelected
    case claudeNotInstalled

    var errorDescription: String? {
        switch self {
        case .noProjectSelected:
            return "No project selected. Please select or add a project first."
        case .claudeNotInstalled:
            return "Claude CLI binary not found. Please install it first."
        }
    }
}
