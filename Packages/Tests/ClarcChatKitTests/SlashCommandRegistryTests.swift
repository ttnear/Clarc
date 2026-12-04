import Foundation
import Testing
@testable import ClarcChatKit

@MainActor
struct SlashCommandRegistryTests {
    @Test func providerChangesSurviveReloadWithoutChangingTheOtherProvider() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var legacy = CustomCommandStore()
        let shared = SlashCommand(name: "team-check", description: "Run team checks")
        legacy.customCommands = [shared]
        legacy.disabledCommands = ["review"]
        let edited = SlashCommand(name: "review", description: "Team review")
        legacy.modifiedDefaults = ["review": edited]
        try JSONEncoder().encode(legacy).write(to: directory.appendingPathComponent("custom_commands.json"))

        let claude = SlashCommandRegistry(provider: .claude, directory: directory)
        #expect(claude.command(named: "review") == edited)
        #expect(!claude.isEnabled(name: "review"))
        claude.setEnabled(name: "review", true)
        claude.removeCustomCommand(name: shared.name)

        let codex = SlashCommandRegistry(provider: .openAI, directory: directory)
        #expect(codex.command(named: "review")?.isInteractive == true)
        #expect(!codex.filtered(by: "/").contains { $0.name == "review" })
        #expect(codex.command(named: shared.name) == shared)
        codex.setEnabled(name: "presets", false)
        let custom = SlashCommand(name: "codex-team", description: "Codex team command")
        codex.addCustomCommand(custom)

        let restored = SlashCommandRegistry(provider: .openAI, directory: directory)
        #expect(!restored.isEnabled(name: "presets"))
        #expect(restored.filtered(by: custom.name) == [custom])
        #expect(restored.command(named: "claude-api") == nil)
        #expect(restored.command(named: "btw")?.name == "side")
        let restoredClaude = SlashCommandRegistry(provider: .claude, directory: directory)
        #expect(restoredClaude.filtered(by: "review").contains(edited))
        #expect(restoredClaude.command(named: custom.name) == nil)
        #expect(restoredClaude.command(named: "presets") == nil)
        #expect(restoredClaude.command(named: "ultraplan") == nil)
    }
}
