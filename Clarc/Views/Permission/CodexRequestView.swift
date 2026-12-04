import SwiftUI
import ClarcChatKit
import ClarcCore

struct CodexRequest: Identifiable {
    let id = UUID()
    let streamID: UUID
    let window: WindowState
    let cwd: String
    let method: String
    let params: [String: Any]
    let reply: ([String: Any]) -> Void
}

struct CodexRequestView: View {
    let request: CodexRequest
    let dismiss: () -> Void
    @State private var answers: [String: String] = [:]
    @State private var content = "{}"

    private var questions: [[String: Any]] { request.params["questions"] as? [[String: Any]] ?? [] }
    private var isElicitation: Bool { request.method == "mcpServer/elicitation/request" }
    private var isForm: Bool { isElicitation && request.params["mode"] as? String != "url" }
    private var formValue: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any]
    }
    private var details: String {
        let params = request.params
        let reason = params["reason"] as? String
        if request.method == "item/commandExecution/requestApproval", let command = params["command"] as? String {
            return [command, params["cwd"] as? String, reason,
                    params["networkApprovalContext"].flatMap { value in
                        guard let context = value as? [String: Any] else { return nil }
                        return context["host"] as? String
                    }].compactMap { $0 }.joined(separator: "\n\n")
        }
        if request.method == "item/fileChange/requestApproval", let changes = params["changes"] as? [[String: Any]] {
            let patches = changes.map { change in
                [change["path"] as? String, change["diff"] as? String].compactMap { $0 }.joined(separator: "\n")
            }
            return (patches + [params["grantRoot"] as? String, reason].compactMap { $0 }).joined(separator: "\n\n")
        }
        let visible = request.params.filter { !["turnId", "itemId", "threadId", "startedAtMs"].contains($0.key) }
        let data = try? JSONSerialization.data(withJSONObject: visible, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                ProviderMark(.openAI, size: 17)
                Text("Codex · " + URL(fileURLWithPath: request.cwd).lastPathComponent).font(.headline)
            }
            Text(request.cwd).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if isElicitation, let raw = request.params["url"] as? String, let url = URL(string: raw),
                       ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                        Link(raw, destination: url)
                    }
                    if questions.isEmpty {
                        Text(details).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        if isForm { TextEditor(text: $content).frame(minHeight: 64) }
                    } else {
                        ForEach(questions.indices, id: \.self) { index in
                            let question = questions[index]
                            let key = question["id"] as? String ?? ""
                            MarkdownContentView(text: question["question"] as? String ?? "").frame(maxWidth: .infinity, alignment: .leading)
                            ForEach(question["options"] as? [[String: String]] ?? [], id: \.self) { option in
                                if let label = option["label"] {
                                    Button { answers[key] = label } label: {
                                        if answers[key] == label { Label(label, systemImage: "checkmark") } else { Text(label) }
                                    }.help(option["description"] ?? "")
                                }
                            }
                            let answer = Binding(get: { answers[key] ?? "" }, set: { answers[key] = $0 })
                            if question["isSecret"] as? Bool == true {
                                SecureField("Answer", text: answer)
                            } else if question["isOther"] as? Bool == true || (question["options"] as? [[String: Any]] ?? []).isEmpty {
                                TextField("Answer", text: answer)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Decline") { respond(false) }
                Spacer()
                Button(questions.isEmpty ? "Allow" : "Submit") { respond(true) }
                    .disabled(isForm && formValue == nil || questions.contains { (answers[$0["id"] as? String ?? ""] ?? "").isEmpty })
            }
        }
        .padding(20).frame(width: 480, height: 360).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func respond(_ allow: Bool) {
        switch request.method {
        case "item/tool/requestUserInput":
            request.reply(["answers": allow ? answers.mapValues { ["answers": [$0]] } : [:]])
        case "item/permissions/requestApproval":
            request.reply(["scope": "turn", "permissions": allow ? request.params["permissions"] ?? [:] : [:]])
        case "mcpServer/elicitation/request":
            request.reply(["action": allow ? "accept" : "decline", "content": allow && isForm ? formValue as Any : NSNull(), "_meta": NSNull()])
        default:
            request.reply(["decision": allow ? "accept" : "decline"])
        }
        dismiss()
    }
}
