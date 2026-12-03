import SwiftUI

struct CodexPluginsView: View {
    let service: CodexService
    let path: () async -> String
    let cwd: String?
    @State private var entries: [Entry] = []
    @State private var search = ""
    @State private var error: String?
    @State private var busy = false
    @State private var selected: Entry?

    private struct Entry: Identifiable {
        let id: String
        let name: String
        let title: String
        let description: String
        let marketplace: String
        let path: String?
        let installed: Bool
        let available: Bool
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Codex Plugins").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(busy)
            }
            TextField("Search plugins", text: $search)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            List(entries.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }) { entry in
                HStack {
                    VStack(alignment: .leading) {
                        Text(entry.title)
                        if !entry.description.isEmpty { Text(entry.description).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Button(entry.installed ? "Uninstall" : "Install") { selected = entry }
                        .disabled(busy || !entry.available)
                }
            }
        }
        .padding(20)
        .task(id: cwd) { await load() }
        .confirmationDialog(selected?.title ?? "", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
                            titleVisibility: .visible, presenting: selected) { entry in
            Button(entry.installed ? "Uninstall" : "Install") { Task { await update(entry) } }
        } message: { entry in Text(entry.marketplace + " · " + entry.description) }
    }

    private func load() async {
        busy = true
        defer { busy = false }
        do {
            let response = try await service.call(path: path(), method: "plugin/list", params: ["cwds": cwd.map { [$0] } ?? []])
            let markets = response["marketplaces"] as? [CodexService.Object] ?? []
            entries = markets.flatMap { market in
                (market["plugins"] as? [CodexService.Object] ?? []).compactMap { item -> Entry? in
                    guard let id = item["id"] as? String, let name = item["name"] as? String,
                          let marketplace = market["name"] as? String else { return nil }
                    let info = item["interface"] as? CodexService.Object
                    return Entry(id: id, name: name, title: info?["displayName"] as? String ?? name,
                                 description: info?["shortDescription"] as? String ?? "", marketplace: marketplace,
                                 path: market["path"] as? String, installed: item["installed"] as? Bool == true,
                                 available: item["availability"] as? String == "AVAILABLE" && item["installPolicy"] as? String == "AVAILABLE")
                }
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func update(_ entry: Entry) async {
        busy = true
        defer { busy = false }
        do {
            var params: CodexService.Object = ["pluginId": entry.id]
            if !entry.installed {
                params = ["pluginName": entry.name]
                if let path = entry.path { params["marketplacePath"] = path }
                else { params["remoteMarketplaceName"] = entry.marketplace }
            }
            let result = try await service.call(path: path(), method: entry.installed ? "plugin/uninstall" : "plugin/install", params: params)
            await load()
            if let apps = result["appsNeedingAuth"] as? [CodexService.Object], !apps.isEmpty {
                error = "Sign in to the required apps in Codex: " + apps.compactMap { $0["name"] as? String }.joined(separator: ", ")
            }
        } catch { self.error = error.localizedDescription }
    }
}
