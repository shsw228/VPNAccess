import AppKit
import SwiftUI

/// 設定と状態の持ち主。プロセスに 1 つだけ作り、どの画面もこれを表示する（画面を開き直しても読み直さない）。
@MainActor
@Observable
final class VPNAccessModel {
    private static var shared: VPNAccessModel?

    static func shared(backend: VPNAccessBackend) -> VPNAccessModel {
        if let shared { return shared }
        let model = VPNAccessModel(backend: backend)
        shared = model
        return model
    }

    /// 設定。読み終わるまでは編集させない（空の設定で上書きしないため）。
    enum ConfigState {
        case loading
        case loaded(VPNAccessConfig)
        case agentUnavailable
        case failed(String)
    }

    /// SSID と VPN の状態。アプリの外で変わるので、画面が出ている間は読み直す。
    enum EnvironmentState {
        case unknown
        case known(VPNAccessSnapshot)
        case agentUnavailable
        case failed(String)
    }

    /// 保存。保存中に設定が変わったら、済んでから最新の設定をもう一度保存する。
    enum SaveState {
        case idle
        case saving
        case savingAgain
        case failed(String)
    }

    enum ConnectionState {
        case idle
        case failed(String)
    }

    private(set) var configState = ConfigState.loading
    private(set) var environment = EnvironmentState.unknown
    private(set) var saveState = SaveState.idle
    private(set) var connectionState = ConnectionState.idle

    @ObservationIgnored private let backend: VPNAccessBackend

    private init(backend: VPNAccessBackend) {
        self.backend = backend
    }

    var config: VPNAccessConfig? {
        if case .loaded(let config) = configState { config } else { nil }
    }

    private var snapshot: VPNAccessSnapshot? {
        if case .known(let snapshot) = environment { snapshot } else { nil }
    }

    var ssid: String? { snapshot?.ssid }
    var locationAuthorized: Bool { snapshot?.locationAuthorized ?? true }
    var services: [String] { snapshot?.services ?? [] }

    func status(of service: String) -> VPNStatus {
        snapshot?.status(of: service) ?? .unknown
    }

    var agentUnavailable: Bool {
        if case .agentUnavailable = configState { return true }
        if case .agentUnavailable = environment { return true }
        return false
    }

    var errorMessage: String? {
        if case .failed(let message) = saveState { return message }
        if case .failed(let message) = connectionState { return message }
        if case .failed(let message) = configState { return message }
        if case .failed(let message) = environment { return message }
        return nil
    }

    /// 画面が出ている間だけ呼び続ける（`.task` から）。設定はまだなら先に読み、外の状態は 2 秒ごとに読み直す。
    func keepFresh() async {
        if case .loading = configState {
            do {
                configState = .loaded(try await backend.config())
            } catch is AgentUnavailableError {
                configState = .agentUnavailable
            } catch {
                configState = .failed(error.localizedDescription)
            }
        }
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func refresh() async {
        do {
            let snapshot = try await backend.snapshot()
            environment = .known(snapshot)
            switch saveState {
            case .idle, .failed: configState = .loaded(snapshot.config)
            // 保存が済んでいない間は、手元の設定のほうが新しい。
            case .saving, .savingAgain: break
            }
        } catch is AgentUnavailableError {
            environment = .agentUnavailable
        } catch {
            environment = .failed(error.localizedDescription)
        }
    }

    func update(_ change: (inout VPNAccessConfig) -> Void) {
        guard var config else { return }
        change(&config)
        configState = .loaded(config)
        save()
    }

    func rule(_ id: VPNAccessRule.ID) -> Binding<VPNAccessRule>? {
        guard config?.rules.contains(where: { $0.id == id }) == true else { return nil }
        return Binding(
            get: { [weak self] in self?.config?.rules.first { $0.id == id } ?? VPNAccessRule() },
            set: { [weak self] rule in
                self?.update { config in
                    if let index = config.rules.firstIndex(where: { $0.id == id }) {
                        config.rules[index] = rule
                    }
                }
            }
        )
    }

    func toggleConnection(_ service: String) async {
        let connect = status(of: service) != .connected
        let ok = (try? await backend.setConnected(connect, service: service)) ?? false
        connectionState = ok ? .idle : .failed("\(service) を切り替えられませんでした")
        await refresh()
    }

    private func save() {
        switch saveState {
        case .saving, .savingAgain:
            saveState = .savingAgain
        case .idle, .failed:
            saveState = .saving
            Task { await saveUntilCurrent() }
        }
    }

    private func saveUntilCurrent() async {
        while let config {
            do {
                try await backend.save(config)
            } catch {
                saveState = .failed("保存できませんでした: \(error.localizedDescription)")
                return
            }
            guard case .savingAgain = saveState else { break }
            saveState = .saving
        }
        saveState = .idle
    }
}

struct VPNAccessSettingsView<Header: View>: View {
    private let model: VPNAccessModel
    private let header: Header
    private let backButton: BackButton

    /// 編集画面から一覧へ戻るボタンの出し方。拡張の画面はウィンドウのツールバーを持たず、標準の戻るボタンが出ない。
    enum BackButton {
        case toolbar
        case inline
    }

    init(backend: VPNAccessBackend, backButton: BackButton = .toolbar, @ViewBuilder header: () -> Header) {
        model = .shared(backend: backend)
        self.backButton = backButton
        self.header = header()
    }

    var body: some View {
        NavigationStack {
            RuleList(model: model, header: header)
                .navigationDestination(for: VPNAccessRule.ID.self) { id in
                    if let rule = model.rule(id) {
                        RuleEditor(rule: rule, model: model, backButton: backButton)
                    }
                }
        }
        .task { await model.keepFresh() }
    }
}

private struct RuleList<Header: View>: View {
    let model: VPNAccessModel
    let header: Header

    var body: some View {
        Form {
            header

            if let message = model.errorMessage {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }

            if model.agentUnavailable {
                Section {
                    Text(AgentUnavailableError().errorDescription ?? "")
                    Button("VPN Access を開く", action: openApp)
                }
            }

            Section {
                LabeledContent("SSID") {
                    Text(model.ssid ?? "読めない／Wi-Fi 未接続")
                }
                if !model.locationAuthorized {
                    Button("VPN Access を開いて許可する", action: openApp)
                    Button("位置情報サービスの設定を開く") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
                    }
                }
            } footer: {
                if !model.locationAuthorized {
                    Text("位置情報サービスが許可されていないため、SSID を読めません。")
                }
            }

            Section {
                if let rules = model.config?.rules {
                    ForEach(rules) { rule in
                        NavigationLink(value: rule.id) {
                            RuleRow(rule: rule, model: model)
                        }
                    }
                    .onDelete { offsets in
                        model.update { $0.rules.remove(atOffsets: offsets) }
                    }
                    .onMove { source, destination in
                        model.update { $0.rules.move(fromOffsets: source, toOffset: destination) }
                    }
                } else {
                    ProgressView()
                }
                Button("ルールを追加") {
                    model.update { $0.rules.append(VPNAccessRule(service: model.services.first ?? "")) }
                }
                .disabled(model.config == nil)
            } header: {
                Text("ルール")
            } footer: {
                Text("対象の URL（`github.com/owner` など）に当てはまる操作で、そのルールの VPN を使います。上のルールから順に調べ、URL が空のルールはすべてに当てはまります。")
            }
        }
        .formStyle(.grouped)
    }

    /// サンドボックスの拡張からはアプリのパスを開けないので、URL スキームで開く。
    private func openApp() {
        NSWorkspace.shared.open(URL(string: "vpnaccess://settings")!)
    }
}

/// 一覧の 1 行。条件をまとめて出す。
private struct RuleRow: View {
    let rule: VPNAccessRule
    let model: VPNAccessModel

    var body: some View {
        LabeledContent {
            if !rule.service.isEmpty {
                let needs = rule.needsVPN(onSSID: model.ssid)
                Text(needs ? "VPN が必要" : "VPN 不要")
                    .foregroundStyle(needs ? .orange : .green)
            }
        } label: {
            Text(rule.title)
            // 名前が空なら見出しが対象の URL なので、重ねて出さない。
            if !rule.name.isEmpty {
                Text("対象: \(rule.urls.isEmpty ? "すべての URL" : rule.urls.joined(separator: "、"))")
            }
            Text("VPN: \(rule.service.isEmpty ? "未設定" : rule.service)・不要な SSID: \(rule.directSSIDs.isEmpty ? "なし" : rule.directSSIDs.joined(separator: "、"))")
        }
    }
}

private struct RuleEditor<Header: View>: View {
    @Binding var rule: VPNAccessRule
    let model: VPNAccessModel
    let backButton: VPNAccessSettingsView<Header>.BackButton
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            if case .inline = backButton {
                Button("ルール一覧", systemImage: "chevron.backward") { dismiss() }
                    .buttonStyle(.borderless)
            }
            Section {
                TextField("名前", text: $rule.name, prompt: Text("未設定"))
                if model.services.isEmpty {
                    LabeledContent("使う VPN") {
                        Text("見つかりません")
                    }
                } else {
                    Picker("使う VPN", selection: $rule.service) {
                        if rule.service.isEmpty {
                            Text("選んでください").tag("")
                        }
                        ForEach(model.services, id: \.self) { Text($0).tag($0) }
                    }
                }
                if !rule.service.isEmpty {
                    let status = model.status(of: rule.service)
                    LabeledContent("状態") {
                        Text(status.label)
                    }
                    Button(status == .connected ? "切断" : "接続") {
                        Task { await model.toggleConnection(rule.service) }
                    }
                    .disabled(status == .connecting || status == .disconnecting || status == .unknown)
                }
                LabeledContent("今の判定") {
                    let needs = rule.needsVPN(onSSID: model.ssid)
                    Text(needs ? "VPN が必要" : "VPN 不要")
                        .foregroundStyle(needs ? .orange : .green)
                }
            } footer: {
                if model.services.isEmpty {
                    Text("VPN サービスはシステム設定の「VPN」で追加してください。")
                }
            }

            StringListSection(title: "対象の URL", items: $rule.urls, prompt: "URL を入力して Return（例: github.com/owner）") {
                Text("空なら、すべての URL に当てはまります。")
            }

            StringListSection(title: "VPN 不要の SSID", items: $rule.directSSIDs, prompt: "SSID を入力して Return") {
                if let ssid = model.ssid, !rule.directSSIDs.contains(ssid) {
                    Button("今の SSID（\(ssid)）を足す") { rule.directSSIDs.append(ssid) }
                }
            }

            Section {
                Button("ルールを削除", role: .destructive) {
                    let id = rule.id
                    dismiss()
                    model.update { $0.rules.removeAll { $0.id == id } }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(rule.title)
    }
}

/// 文字列の一覧を、1 項目 1 行で編集する。
private struct StringListSection<Footer: View>: View {
    let title: String
    @Binding var items: [String]
    /// 末尾の入力欄に出す説明。項目と同じ列に並ぶので、ラベルは付けない。
    let prompt: String
    @ViewBuilder let footer: Footer
    @State private var newItem = ""

    var body: some View {
        Section {
            ForEach(items, id: \.self) { item in
                Text(item)
            }
            .onDelete { items.remove(atOffsets: $0) }
            TextField(title, text: $newItem, prompt: Text(prompt))
                .labelsHidden()
                .onSubmit {
                    let item = newItem.trimmingCharacters(in: .whitespacesAndNewlines)
                    newItem = ""
                    if !item.isEmpty, !items.contains(item) { items.append(item) }
                }
        } header: {
            Text(title)
        } footer: {
            footer
        }
    }
}

extension VPNAccessSettingsView where Header == EmptyView {
    init(backend: VPNAccessBackend, backButton: BackButton = .toolbar) {
        self.init(backend: backend, backButton: backButton) { EmptyView() }
    }
}
