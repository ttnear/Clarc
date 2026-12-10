# Clarc

Clarc is a native macOS workspace for Claude Code and OpenAI Codex. Open a local repository, ask Claude to explore a change, then switch to Codex to implement it in the same conversation. Clarc keeps the transcript, project files, and tool approvals in one window.

**[Download Clarc 2.1.1 for macOS](https://github.com/ttnear/Clarc/releases/download/v2.1.1/Clarc-2.1.1.zip)** · [Release notes](https://github.com/ttnear/Clarc/releases/tag/v2.1.1) · macOS 15 or later

![Clarc showing a conversation with Claude and Codex beside the project history](docs/screenshot.png)

## Get started

1. Download the ZIP, unzip it, and move **Clarc.app** to **Applications**. You can also install Clarc with `brew install --cask clarc`.
2. Install and sign in to the CLI for the engine you want to use. For Codex, run `codex login`. See the [Claude Code setup guide](https://code.claude.com/docs/en/setup) or the [Codex CLI guide](https://developers.openai.com/codex/cli/).
3. Open Clarc, add a project folder with **+**, and choose a model in the chat controls. Ask a question about the project or drop in a file for context.

Check CLI versions and update them in **Settings**. Clarc itself receives signed updates through Sparkle.

## Work across conversations

- **Switch engines mid-chat.** Continue a Claude conversation with Codex or switch back. Provider icons identify replies and show which engines took part in each conversation.
- **Pick up where you left off.** Search history, pin an ongoing task, or mark finished work complete. Drafts, attachments, and queued messages stay with their conversation when you switch projects. Clarc can also open a local conversation that survives only in a backup.
- **Work in parallel.** Double-click a project tab to give it a separate window. An in-progress response can continue while you read or work on another conversation.
- **Review and steer a response.** Inspect tool requests and proposed edits, expand thinking and tool output, queue a follow-up, or stop the current response. Use the model, effort, and permission controls available for the selected engine.

## Work with project files

Switch the sidebar to **Files** to browse or search the repository. Preview a file, inspect its changes, or insert its path into the conversation. The inspector also holds an embedded terminal and project notes.

![Clarc with the Files sidebar open beside a discussion about search behavior](docs/workspace-files.png)

Clarc can also clone GitHub repositories, run custom slash commands, and save frequently used prompts or terminal commands as shortcut buttons. Type `/codex` to open the interactive Codex CLI in the project. Interface languages include English, Korean, Japanese, Spanish, Simplified Chinese, and Traditional Chinese.

## Build from source

Open `Clarc.xcodeproj` in Xcode with the Swift 6.2 or later toolchain, or build and run the tests from the repository root.

```bash
xcodebuild -project Clarc.xcodeproj -scheme Clarc -configuration Debug build
xcodebuild test -project Clarc.xcodeproj -scheme Clarc -destination 'platform=macOS'
swift test --package-path Packages
```

The macOS app lives in `Clarc/`. Shared models and transcript loading live in `Packages/Sources/ClarcCore/`, and the chat interface lives in `Packages/Sources/ClarcChatKit/`. The scripts in `scripts/` build, notarize, and publish releases.

## License

Clarc is available under the [Apache License 2.0](LICENSE).
