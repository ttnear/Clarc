import SwiftUI
import ClarcCore

struct StatusLineView: View {
    @Environment(ChatBridge.self) private var chatBridge
    @Environment(WindowState.self) private var windowState
    @State private var rateLimit: RateLimitUsage?

    private var modelDisplayName: String {
        chatBridge.modelDisplayName
    }

    private var totalResponseDuration: Double {
        // Sourced from the cumulative session stat (persisted per session) rather
        // than summing live message durations, so it shows on session open before
        // any new response. durationMs is milliseconds.
        chatBridge.sessionStats.durationMs / 1000
    }

    private var contextPercentage: Double? {
        guard let pct = chatBridge.lastTurnContextUsedPercentage else { return nil }
        return min(pct, 100)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            statusSegments
            ScrollView(.horizontal) {
                statusSegments.fixedSize(horizontal: true, vertical: false)
            }
            .scrollIndicators(.hidden)
        }
        .lineLimit(1)
        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
        .monospacedDigit()
        .padding(.horizontal, 12)
        .frame(height: 28)
        .padding(.bottom, 4)
        .background(ClaudeTheme.surfacePrimary)
        .overlay(alignment: .top) {
            ClaudeTheme.borderSubtle.frame(height: 0.5)
        }
        .task(id: chatBridge.usesCodex) {
            rateLimit = nil
            await refreshRateLimit()
            // Retry after 5 seconds if initial load fails
            if rateLimit == nil {
                try? await Task.sleep(for: .seconds(5))
                await refreshRateLimit()
            }
        }
        .onChange(of: chatBridge.isStreaming) { old, new in
            if old && !new {
                Task { await refreshRateLimit() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshRateLimit() }
        }
    }

    private var statusSegments: some View {
        HStack(spacing: 10) {
            if let project = windowState.selectedProject {
                segment(icon: "folder.fill", text: abbreviatePath(project.path), color: ClaudeTheme.textSecondary)
            }

            HStack(spacing: 4) {
                ProviderMark(ChatProvider(usesCodex: chatBridge.usesCodex), size: ClaudeTheme.size(13))
                Text(modelDisplayName).foregroundStyle(ClaudeTheme.textSecondary)
            }

            Divider().frame(height: 12)

            if !chatBridge.usesCodex {
                rateLimitSegment(label: String(localized: "5h", bundle: .module), icon: "clock", percent: rateLimit?.fiveHourPercent, resetsAt: rateLimit?.fiveHourResetsAt)
            }
            rateLimitSegment(label: String(localized: "7d", bundle: .module), icon: "calendar", percent: rateLimit?.sevenDayPercent, resetsAt: rateLimit?.sevenDayResetsAt)

            Divider().frame(height: 12)

            HStack(spacing: 4) {
                Image(systemName: "memorychip")
                    .font(.system(size: ClaudeTheme.size(10)))
                Text("context", bundle: .module)
                if let ctxPct = contextPercentage {
                    miniBar(percent: ctxPct)
                    Text("\(Int(ctxPct))%")
                        .foregroundStyle(colorForPercent(ctxPct))
                } else {
                    Text("--")
                }
            }
            .foregroundStyle(ClaudeTheme.textTertiary)

            Spacer()

            HStack(spacing: 4) {
                Image(systemName: "stopwatch")
                    .font(.system(size: ClaudeTheme.size(10)))
                Text(formatTotalDuration(totalResponseDuration))
            }
            .foregroundStyle(ClaudeTheme.textTertiary)
        }
    }

    // MARK: - Segment

    private func segment(icon: String, text: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: ClaudeTheme.size(10)))
            Text(text)
        }
        .foregroundStyle(color)
    }

    // MARK: - Rate Limit Segment

    @ViewBuilder
    private func rateLimitSegment(label: String, icon: String, percent: Double?, resetsAt: Date?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: ClaudeTheme.size(10)))
            Text(label)
                .foregroundStyle(ClaudeTheme.textTertiary)
            if let pct = percent {
                miniBar(percent: pct)
                Text("\(Int(pct))%")
                    .foregroundStyle(colorForPercent(pct))
                if let resets = resetsAt {
                    Text(shortCountdown(until: resets))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
            } else {
                Text("--")
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
        }
    }

    // MARK: - Mini Progress Bar

    private func miniBar(percent: Double, width: Int = 5) -> some View {
        let filled = max(0, min(width, Int((percent / 100.0) * Double(width))))
        let empty = width - filled
        let color = colorForPercent(percent)

        return HStack(spacing: 1) {
            ForEach(0..<filled, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1)
                    .fill(color)
                    .frame(width: 4, height: 10)
            }
            ForEach(0..<empty, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1)
                    .fill(ClaudeTheme.borderSubtle)
                    .frame(width: 4, height: 10)
            }
        }
    }

    // MARK: - Helpers

    private func colorForPercent(_ pct: Double) -> Color {
        if pct >= 90 { return ClaudeTheme.statusError }
        if pct >= 70 { return ClaudeTheme.statusWarning }
        return ClaudeTheme.statusSuccess
    }

    private func makeCountdownFormatter() -> DateComponentsFormatter {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        f.allowedUnits = [.day, .hour, .minute]
        f.calendar = Calendar.current
        return f
    }

    private func shortCountdown(until date: Date) -> String {
        let remaining = date.timeIntervalSinceNow
        guard remaining > 0 else { return "" }
        return makeCountdownFormatter().string(from: remaining) ?? ""
    }

    private func formatTotalDuration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "—" }
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        f.allowedUnits = [.hour, .minute, .second]
        return f.string(from: seconds) ?? "—"
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func refreshRateLimit() async {
        let usesCodex = chatBridge.usesCodex
        let usage = await chatBridge.fetchRateLimit()
        guard chatBridge.usesCodex == usesCodex, !Task.isCancelled else { return }
        rateLimit = usage
    }
}
