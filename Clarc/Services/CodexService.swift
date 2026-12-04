import Foundation
import ClarcCore

/// One stdio connection per active turn. A saved thread ID reconnects subsequent turns.
@MainActor
final class CodexConnection {
    typealias Object = [String: Any]
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Object, Error>] = [:]
    var receive: ((String, Object, Any?) -> Void)?
    var disconnected: ((Error) -> Void)?
    private var closed = false
    let termination: Task<Void, Never>

    init(path: String) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["codex", "app-server"]
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": path]) { _, new in new }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let (exits, signal) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in signal.finish() }
        try process.run()
        termination = Task { for await _ in exits {} }
        Task { [weak self, output] in
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    guard let self else { return }
                    let json = try JSONSerialization.jsonObject(with: Data(line.utf8))
                    guard let message = json as? Object else { continue }
                    if let method = message["method"] as? String {
                        self.receive?(method, message["params"] as? Object ?? [:], message["id"])
                    } else if let id = message["id"] as? Int, let waiter = self.pending.removeValue(forKey: id) {
                        if let error = message["error"] as? Object {
                            waiter.resume(throwing: Self.error(error["message"] as? String ?? "Codex request failed"))
                        } else {
                            waiter.resume(returning: message["result"] as? Object ?? [:])
                        }
                    }
                }
                self?.close(Self.error("Codex app-server disconnected. Check the Codex installation and login."))
            } catch { self?.close(error) }
        }
    }

    static func error(_ message: String) -> NSError {
        NSError(domain: "Clarc.Codex", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func write(_ object: Object) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func request(_ method: String, _ params: Object) async throws -> Object {
        guard !closed else { throw Self.error("Codex connection closed") }
        nextID += 1
        let id = nextID
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try write(["id": id, "method": method, "params": params])
                pending[id] = continuation
            } catch { continuation.resume(throwing: error) }
        }
    }

    func initialize() async throws {
        _ = try await request("initialize", ["clientInfo": ["name": "clarc", "version": "1"], "capabilities": ["experimentalApi": true]])
        try write(["method": "initialized"])
    }

    func close(_ error: Error = CancellationError(), afterCompletedTurn: Bool = false) {
        guard !closed else { return }
        closed = true
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            Task { [process] in
                // EOF after a terminal event lets the server flush and release its writer.
                if afterCompletedTurn { try? await Task.sleep(for: .seconds(3)) }
                guard process.isRunning else { return }
                process.terminate()
                try? await Task.sleep(for: .seconds(2))
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        for waiter in pending.values { waiter.resume(throwing: error) }
        pending.removeAll()
        disconnected?(error)
        disconnected = nil
        receive = nil
    }
}

@MainActor
final class CodexService {
    typealias Object = CodexConnection.Object
    static let prefix = "codex:"
    static let defaultModel = "codex:default"
    private var connections: [UUID: CodexConnection] = [:]
    private var threadWriters: [String: CodexConnection] = [:]
    private var failures: [UUID: String] = [:]
    private var interrupts: [UUID: () -> Void] = [:]

    private var activeTurns: [UUID: (thread: String, turn: String)] = [:]

    private static func input(prompt: String, images: [String]) -> [Object] {
        [["type": "text", "text": prompt, "text_elements": []]] +
            images.map { ["type": "localImage", "path": $0] }
    }

    func steer(id: UUID, prompt: String, images: [String], temporaryFiles: [String]) async throws {
        guard let target = activeTurns[id], let connection = connections[id] else {
            throw CodexConnection.error(String(localized: "No active Codex turn."))
        }
        _ = try await connection.request("turn/steer", [
            "threadId": target.thread, "expectedTurnId": target.turn,
            "input": Self.input(prompt: prompt, images: images)
        ])
        if !temporaryFiles.isEmpty {
            Task {
                await connection.termination.value
                for path in temporaryFiles { try? FileManager.default.removeItem(atPath: path) }
            }
        }
    }

    func installedVersion(path: String) async throws -> String {
        let output = try await CLIMaintenance.run(["codex", "--version"], path: path,
                                               failure: String(localized: "Codex CLI command failed."))
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count == 2, fields[0] == "codex-cli" { return String(fields[1]) }
        }
        throw CodexConnection.error(String(localized: "Could not read the Codex CLI version."))
    }

    func updateCLI(path: String) async throws {
        _ = try await CLIMaintenance.run(["codex", "update"], path: path,
                                               failure: String(localized: "Codex CLI command failed."))
    }

    private func registerWriter(_ connection: CodexConnection, for thread: String) {
        threadWriters[thread] = connection
        Task {
            await connection.termination.value
            if threadWriters[thread] === connection { threadWriters[thread] = nil }
        }
    }

    func call(path: String, method: String, params: Object) async throws -> Object {
        let connection = try CodexConnection(path: path)
        defer { connection.close() }
        try await connection.initialize()
        return try await connection.request(method, params)
    }

    static func missingThread(_ message: String) -> Bool {
        let detail = message.lowercased()
        return detail.contains("thread not found") || detail.contains("no rollout found") || detail.contains("unknown thread")
    }

    func completedReply(sessionID: String, path: String, marker: String) async -> String? {
        guard let response = try? await call(path: path, method: "thread/read",
                                              params: ["threadId": sessionID, "includeTurns": true]),
              let thread = response["thread"] as? Object, thread["id"] as? String == sessionID,
              let turn = (thread["turns"] as? [Object])?.last, turn["status"] as? String == "completed",
              let items = turn["items"] as? [Object],
              let user = items.first(where: { $0["type"] as? String == "userMessage" }),
              let content = user["content"] as? [Object],
              (content.first?["text"] as? String)?.hasPrefix(marker) == true,
              let final = items.last(where: { $0["type"] as? String == "agentMessage" }),
              final["phase"] as? String != "commentary" else { return nil }
        return final["text"] as? String
    }

    func rateLimits(path: String) async throws -> RateLimitUsage? {
        let result = try await call(path: path, method: "account/rateLimits/read", params: [:])
        guard let limits = result["rateLimits"] as? Object else { return nil }
        let windows = [limits["primary"], limits["secondary"]].compactMap { $0 as? Object }
        let short = windows.first { $0["windowDurationMins"] as? Int == 300 }
        let long = windows.first { $0["windowDurationMins"] as? Int == 10080 }
        guard short != nil || long != nil else { return nil }
        return .init(fiveHourPercent: short?["usedPercent"] as? Double, sevenDayPercent: long?["usedPercent"] as? Double,
                     fiveHourResetsAt: (short?["resetsAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
                     sevenDayResetsAt: (long?["resetsAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
    }

    struct ServiceTier: Identifiable {
        let id: String
        let name: String
        let description: String
    }

    struct Model {
        let id: String
        let efforts: [String]
        let isDefault: Bool
        var defaultEffort: String?
        var effortDescriptions: [String: String] = [:]
        var serviceTiers: [ServiceTier] = []
        var defaultServiceTier: String?
    }

    func models(path: String) async throws -> [Model] {
        let connection = try CodexConnection(path: path)
        defer { connection.close() }
        try await connection.initialize()
        var params: Object = [:]
        var models: [Model] = []
        repeat {
            let result = try await connection.request("model/list", params)
            models += (result["data"] as? [Object] ?? []).compactMap { item in
                guard let id = item["model"] as? String else { return nil }
                let options = item["supportedReasoningEfforts"] as? [Object] ?? []
                var descriptions: [String: String] = [:]
                let efforts = options.compactMap { option -> String? in
                    guard let effort = option["reasoningEffort"] as? String else { return nil }
                    descriptions[effort] = option["description"] as? String
                    return effort
                }
                let tiers = (item["serviceTiers"] as? [Object] ?? []).compactMap { tier -> ServiceTier? in
                    guard let id = tier["id"] as? String, let name = tier["name"] as? String else { return nil }
                    return ServiceTier(id: id, name: name, description: tier["description"] as? String ?? "")
                }
                return Model(id: id, efforts: efforts, isDefault: item["isDefault"] as? Bool == true,
                             defaultEffort: item["defaultReasoningEffort"] as? String,
                             effortDescriptions: descriptions, serviceTiers: tiers, defaultServiceTier: item["defaultServiceTier"] as? String)
            }
            guard let cursor = result["nextCursor"] as? String else { break }
            params["cursor"] = cursor
        } while true
        return models
    }

    static func policy(for mode: PermissionMode) -> (sandbox: String, approval: String, reviewer: String) {
        switch mode {
        case .default: ("read-only", "on-request", "user")
        case .acceptEdits: ("workspace-write", "on-request", "user")
        case .auto: ("workspace-write", "on-request", "auto_review")
        case .plan: ("read-only", "never", "user")
        case .bypassPermissions: ("danger-full-access", "never", "user")
        }
    }

    func cancel(_ id: UUID) {
        guard let connection = connections[id] else { return }
        if let interrupt = interrupts.removeValue(forKey: id) {
            interrupt()
            // Allow the server to cancel running tools and persist the interrupted turn.
            Task {
                try? await Task.sleep(for: .seconds(3))
                if self.connections[id] === connection { connection.close() }
                self.failures[id] = nil
            }
        } else {
            connection.close()
            failures[id] = nil
        }
    }

    func takeError(_ id: UUID) -> String? { failures.removeValue(forKey: id) }

    func send(id: UUID, path: String, cwd: String, session: String?, model: String,
              effort: String?, serviceTier: String? = nil, mode: PermissionMode, prompt: String, images: [String], missingThreadPrompt: (() -> String)? = nil,
              beforeTurn: ((String) async throws -> Void)? = nil,
              requestInput: @escaping (String, Object, @escaping (Object) -> Void) -> Void) -> AsyncStream<StreamEvent> {
        let (stream, events) = AsyncStream<StreamEvent>.makeStream()
        let connection: CodexConnection
        do { connection = try CodexConnection(path: path) }
        catch {
            failures[id] = error.localizedDescription
            events.finish()
            return stream
        }
        connections[id] = connection
        var threadID = session
        var finished = false
        var usage: UsageInfo?
        var percent: Double?
        var streamed = Set<String>()
        var possibleDirectives: [String: String] = [:]
        var pendingChanges: [String: [Object]] = [:]
        func finish(_ error: String?, afterCompletedTurn: Bool = false) {
            guard !finished else { return }
            finished = true
            failures[id] = error
            if let threadID {
                events.yield(.result(.init(durationMs: nil, totalCostUsd: nil, sessionId: threadID,
                    isError: error != nil, totalTurns: 1, usage: usage,
                    contextWindow: percent.map { .init(usedPercentage: $0, remainingPercentage: 100 - $0) })))
            }
            events.finish()
            activeTurns[id] = nil
            interrupts[id] = nil
            connections.removeValue(forKey: id)?.close(afterCompletedTurn: afterCompletedTurn)
        }
        connection.disconnected = { error in finish(error.localizedDescription) }
        connection.receive = { method, params, requestID in
            if let requestID {
                let supported = ["item/commandExecution/requestApproval", "item/fileChange/requestApproval",
                                 "item/permissions/requestApproval", "item/tool/requestUserInput", "mcpServer/elicitation/request"]
                if supported.contains(method) {
                    var details = params
                    if let item = params["itemId"] as? String, let changes = pendingChanges[item] { details["changes"] = changes }
                    requestInput(method, details) { reply in
                        try? connection.write(["id": requestID, "result": reply])
                    }
                } else {
                    try? connection.write(["id": requestID, "error": ["code": -32601, "message": "Unsupported client request: " + method]])
                }
                return
            }
            switch method {
            case "turn/started":
                if let threadID, let turn = params["turn"] as? Object, let turnID = turn["id"] as? String {
                    self.activeTurns[id] = (threadID, turnID)
                    events.yield(.codexTurn(turnID))
                    self.interrupts[id] = {
                        try? connection.write(["id": -1, "method": "turn/interrupt", "params": ["threadId": threadID, "turnId": turnID]])
                    }
                }
            case "item/agentMessage/delta", "item/plan/delta", "item/reasoning/summaryTextDelta":
                if let delta = params["delta"] as? String, let item = params["itemId"] as? String {
                    guard !delta.isEmpty else { return }
                    var text = delta
                    if method == "item/agentMessage/delta", !streamed.contains(item) {
                        text = (possibleDirectives.removeValue(forKey: item) ?? "") + delta
                        if CodexResponsePresentation.couldBeBrowserCompletion(text) || CodexResponsePresentation.isBrowserCompletion(text) {
                            possibleDirectives[item] = text
                            return
                        }
                    }
                    streamed.insert(item)
                    events.yield(.codexText(text, itemID: item, isReasoning: method.contains("reasoning")))
                }
            case "item/started":
                if let item = params["item"] as? Object, let id = item["id"] as? String,
                   let changes = item["changes"] as? [Object] { pendingChanges[id] = changes }
            case "item/completed":
                guard let item = params["item"] as? Object, let type = item["type"] as? String,
                      let itemID = item["id"] as? String else { return }
                pendingChanges[itemID] = nil
                switch type {
                case "agentMessage", "plan", "reasoning":
                    if !streamed.contains(itemID) {
                        let text = item["text"] as? String ?? possibleDirectives.removeValue(forKey: itemID) ?? (item["summary"] as? [String])?.joined(separator: "\n") ?? ""
                        possibleDirectives[itemID] = nil
                        if type == "agentMessage", CodexResponsePresentation.isBrowserCompletion(text) { return }
                        guard !text.isEmpty else { return }
                        streamed.insert(itemID)
                        events.yield(.codexText(text, itemID: itemID, isReasoning: type == "reasoning"))
                    }
                case "fileChange":
                    for (index, change) in (item["changes"] as? [Object] ?? []).enumerated() {
                        let path = change["path"] as? String ?? ""
                        let diff = change["diff"] as? String ?? ""
                        events.yield(.codexTool(.init(id: itemID + "-file-" + String(index), name: "Edit",
                            input: ["file_path": .string(path)], result: diff, isError: item["status"] as? String == "failed")))
                    }
                case "mcpToolCall", "dynamicToolCall":
                    let name = item["tool"] as? String ?? type
                    let arguments = item["arguments"] ?? NSNull()
                    let data = try? JSONSerialization.data(withJSONObject: arguments, options: .fragmentsAllowed)
                    var input: [String: JSONValue] = ["type": .string(type)]
                    if let data { input["arguments"] = try? JSONDecoder().decode(JSONValue.self, from: data) }
                    if let server = item["server"] as? String { input["server"] = .string(server) }
                    let error = item["error"] as? Object
                    let result = item["result"] as? Object
                    let failed = error != nil || item["status"] as? String == "failed"
                        || item["success"] as? Bool == false || result?["isError"] as? Bool == true
                    let output = error ?? result ?? item["contentItems"] ?? item["status"] ?? ""
                    let outputData = try? JSONSerialization.data(withJSONObject: output, options: .fragmentsAllowed)
                    events.yield(.codexTool(.init(id: itemID, name: name, input: input,
                        result: outputData.map { String(decoding: $0, as: UTF8.self) }, isError: failed)))
                case "userMessage": break
                case "contextCompaction":
                    events.yield(.system(.init(subtype: "compact_boundary", sessionId: nil, tools: nil, model: nil, claudeCodeVersion: nil)))
                default:
                    let name = type == "commandExecution" ? "Bash" : item["tool"] as? String ?? type
                    let data = (try? JSONSerialization.data(withJSONObject: item)) ?? Data()
                    let input = (try? JSONDecoder().decode([String: JSONValue].self, from: data)) ?? [:]
                    let result = item["aggregatedOutput"] as? String ?? (type == "commandExecution" ? "" : String(decoding: data, as: UTF8.self))
                    events.yield(.codexTool(.init(id: itemID, name: name, input: input, result: result, isError: item["status"] as? String == "failed")))
                }
            case "thread/tokenUsage/updated":
                if let tokens = params["tokenUsage"] as? Object, let last = tokens["last"] as? [String: Int] {
                    let cached = last["cachedInputTokens"] ?? 0
                    usage = .init(inputTokens: max(0, (last["inputTokens"] ?? 0) - cached), outputTokens: last["outputTokens"] ?? 0,
                                  cacheCreationInputTokens: last["cacheWriteInputTokens"] ?? 0, cacheReadInputTokens: cached)
                    if let size = tokens["modelContextWindow"] as? Double, size > 0 {
                        percent = min(100, Double(last["totalTokens"] ?? 0) / size * 100)
                    }
                }
            case "turn/completed":
                let turn = params["turn"] as? Object
                let error = turn?["error"] as? Object
                let failure = turn?["status"] as? String == "completed" ? nil : error?["message"] as? String ?? "Codex turn did not complete"
                finish(failure, afterCompletedTurn: true)
            default: break
            }
        }
        Task {
            do {
                try await connection.initialize()
                var params: Object = ["cwd": cwd]
                if model != Self.defaultModel { params["model"] = String(model.dropFirst(Self.prefix.count)) }
                if let session { params["threadId"] = session }
                let policy = Self.policy(for: mode)
                params["sandbox"] = policy.sandbox
                params["approvalPolicy"] = policy.approval
                params["approvalsReviewer"] = policy.reviewer
                let result: Object
                var turnPrompt = prompt
                if let session {
                    // The previous app-server can still own the writer after turn/completed.
                    while let previous = threadWriters[session] {
                        await previous.termination.value
                        if threadWriters[session] === previous { threadWriters[session] = nil }
                    }
                    guard !finished else { return }
                    registerWriter(connection, for: session)
                    do {
                        result = try await connection.request("thread/resume", params)
                    } catch where missingThreadPrompt != nil && Self.missingThread(error.localizedDescription) {
                        // No turn/start has been issued. Only this specific resume
                        // rejection permits replaying context into a fresh thread.
                        params.removeValue(forKey: "threadId")
                        turnPrompt = missingThreadPrompt?() ?? prompt
                        result = try await connection.request("thread/start", params)
                    } catch where error.localizedDescription.contains("thread \(session) already has an active writer") {
                        throw CodexConnection.error(String(localized: "This conversation is in use. Try again when the other response has stopped."))
                    }
                } else {
                    result = try await connection.request("thread/start", params)
                }
                guard let thread = result["thread"] as? Object, let sid = thread["id"] as? String else {
                    throw CodexConnection.error("Codex returned no thread ID")
                }
                if session != sid { registerWriter(connection, for: sid) }
                threadID = sid
                try await beforeTurn?(sid)
                guard !finished else { return }
                events.yield(.system(.init(subtype: "init", sessionId: sid, tools: nil, model: result["model"] as? String, claudeCodeVersion: nil)))
                var turn: Object = ["threadId": sid, "input": Self.input(prompt: turnPrompt, images: images)]
                if let serviceTier { turn["serviceTierForTurn"] = serviceTier }
                if let effort, effort != "ultracode" { turn["effort"] = effort }
                if mode == .plan, let active = result["model"] as? String {
                    turn["collaborationMode"] = ["mode": "plan", "settings": ["model": active, "reasoning_effort": effort as Any, "developer_instructions": NSNull()]]
                }
                _ = try await connection.request("turn/start", turn)
            } catch { finish(error.localizedDescription) }
        }
        return stream
    }
}
