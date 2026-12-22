import AppKit
import SwiftUI

@MainActor
@Observable
final class VPNAccessModel {
    private(set) var snapshot: VPNAccessSnapshot?
    private(set) var agentUnavailable = false
    var errorMessage: String?

    @ObservationIgnored private let backend: VPNAccessBackend
    @ObservationIgnored private var timer: Timer?

    init(backend: VPNAccessBackend) {
        self.backend = backend
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    var config: VPNAccessConfig { snapshot?.config ?? VPNAccessConfig() }
    var ssid: String? { snapshot?.ssid }

    func refresh() async {
        do {
            snapshot = try await backend.snapshot()
            agentUnavailable = false
        } catch is AgentUnavailableError {
            agentUnavailable = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func update(_ change: (inout VPNAccessConfig) -> Void) async {
        var config = config
        change(&config)
        do {
            try await backend.save(config)
            errorMessage = nil
        } catch {
            errorMessage = "保存できませんでした: \(error.localizedDescription)"
        }
        await refresh()
    }

    func updateRule(_ id: VPNAccessRule.ID, _ change: @escaping (inout VPNAccessRule) -> Void) async {
        await update { config in
            if let index = config.rules.firstIndex(where: { $0.id == id }) {
                change(&config.rules[index])
            }
        }
    }

    func toggleConnection(_ service: String) async {
        let connect = snapshot?.status(of: service) != .connected
        let ok = (try? await backend.setConnected(connect, service: service)) ?? false
        errorMessage = ok ? nil : "\(service) を切り替えられませんでした"
        await refresh()
    }
}

struct VPNAccessSettingsView<Header: View>: View {
    @State private var model: VPNAccessModel
    private let header: Header

    init(backend: VPNAccessBackend, @ViewBuilder header: () -> Header) {
        _model = State(initialValue: VPNAccessModel(backend: backend))
        self.header = header()
    }

    var body: some View {
        Form {
            header

            if model.agentUnavailable {
                Section {
                    Text(AgentUnavailableError().errorDescription ?? "")
                    Button("VPN Access を開く", action: openApp)
                }
            }

            Section("今の Wi-Fi") {
                if let snapshot = model.snapshot, !snapshot.locationAuthorized {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("位置情報サービスが許可されていないため、SSID を読めません。VPN Access を開いて許可してください。")
                        HStack {
                            Button("VPN Access を開く", action: openApp)
                            Button("位置情報サービスの設定を開く") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
                            }
                        }
                    }
                }
                LabeledContent("SSID") {
                    HStack {
                        Text(model.ssid ?? "（読めない／未接続）")
                        Button {
                            Task { await model.refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("読み直す")
                    }
                }
            }

            ForEach(model.config.rules) { rule in
                RuleSection(rule: rule, model: model)
            }

            Section {
                Button("ルールを追加") {
                    Task { await model.update { $0.rules.append(VPNAccessRule(name: "新しいルール")) } }
                }
                Text("対象の URL（`github.com/owner` など）に当てはまる操作で、そのルールの VPN を使います。上のルールから順に調べ、URL が空のルールはすべてに当てはまります。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let message = model.errorMessage {
                Text(message).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
    }

    private func openApp() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.shsw228.vpnaccess") else { return }
        NSWorkspace.shared.open(url)
    }
}

private struct RuleSection: View {
    let rule: VPNAccessRule
    let model: VPNAccessModel

    var body: some View {
        Section {
            CommitField(title: "名前", value: rule.name) { name in
                Task { await model.updateRule(rule.id) { $0.name = name } }
            }

            let services = model.snapshot?.services ?? []
            if services.isEmpty {
                Text("VPN サービスが見つかりません。システム設定の「VPN」で追加してください。")
                    .foregroundStyle(.secondary)
            } else {
                Picker("使う VPN", selection: Binding(
                    get: { rule.service },
                    set: { name in Task { await model.updateRule(rule.id) { $0.service = name } } }
                )) {
                    if rule.service.isEmpty {
                        Text("選んでください").tag("")
                    }
                    ForEach(services, id: \.self) { Text($0).tag($0) }
                }
            }
            if !rule.service.isEmpty, let status = model.snapshot?.status(of: rule.service) {
                LabeledContent("状態") {
                    HStack {
                        Text(status.label)
                        Button(status == .connected ? "切断" : "接続") {
                            Task { await model.toggleConnection(rule.service) }
                        }
                        .disabled(status == .connecting || status == .disconnecting || status == .unknown)
                    }
                }
            }
            LabeledContent("今の Wi-Fi で") {
                let needs = rule.needsVPN(onSSID: model.ssid)
                Text(needs ? "VPN が必要" : "VPN 不要")
                    .foregroundStyle(needs ? .orange : .green)
            }

            EditableList(title: "対象の URL", items: rule.urls, empty: "すべての URL", placeholder: "github.com/owner") { urls in
                Task { await model.updateRule(rule.id) { $0.urls = urls } }
            }
            EditableList(title: "VPN 不要の SSID", items: rule.directSSIDs, empty: "登録なし", placeholder: "SSID") { ssids in
                Task { await model.updateRule(rule.id) { $0.directSSIDs = ssids } }
            }
            HStack {
                Button("今の SSID を VPN 不要に登録") {
                    if let ssid = model.ssid {
                        Task { await model.updateRule(rule.id) { $0.directSSIDs.append(ssid) } }
                    }
                }
                .disabled(model.ssid == nil || !rule.needsVPN(onSSID: model.ssid))
                Spacer()
                Button("ルールを削除", role: .destructive) {
                    Task { await model.update { $0.rules.removeAll { $0.id == rule.id } } }
                }
            }
        } header: {
            Text(rule.title.isEmpty ? "ルール" : rule.title)
        }
    }
}

/// 2 秒ごとの読み直しで入力中の文字が消えないよう、確定したときだけ保存する。
private struct CommitField: View {
    let title: String
    let value: String
    let commit: (String) -> Void
    @State private var text = ""

    var body: some View {
        TextField(title, text: $text)
            .onAppear { text = value }
            .onChange(of: value) { text = value }
            .onSubmit { if text != value { commit(text) } }
    }
}

private struct EditableList: View {
    let title: String
    let items: [String]
    let empty: String
    let placeholder: String
    let save: ([String]) -> Void
    @State private var newItem = ""

    var body: some View {
        LabeledContent(title) {
            VStack(alignment: .trailing) {
                if items.isEmpty {
                    Text(empty).foregroundStyle(.secondary)
                }
                ForEach(items, id: \.self) { item in
                    HStack {
                        Text(item)
                        Button(role: .destructive) {
                            save(items.filter { $0 != item })
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("外す")
                    }
                }
                HStack {
                    TextField(placeholder, text: $newItem)
                        .onSubmit(add)
                    Button("追加", action: add)
                        .disabled(newItem.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func add() {
        let item = newItem.trimmingCharacters(in: .whitespacesAndNewlines)
        newItem = ""
        guard !item.isEmpty, !items.contains(item) else { return }
        save(items + [item])
    }
}

extension VPNAccessSettingsView where Header == EmptyView {
    init(backend: VPNAccessBackend) {
        self.init(backend: backend) { EmptyView() }
    }
}
