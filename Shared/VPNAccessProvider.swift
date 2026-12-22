import PerchKit

/// `values` のキー: `ssid`（読めなければ空）、`location`（`authorized` / `denied`）。
/// 操作の ID は `connect:<VPN サービス名>` / `disconnect:<VPN サービス名>`。
struct VPNAccessProvider: PerchToolProvider {
    let backend: VPNAccessBackend

    func summary() async -> PerchToolSummary {
        Self.summary(from: try? await backend.snapshot())
    }

    func status() async -> [PerchToolStatusItem] {
        Self.status(from: try? await backend.snapshot())
    }

    /// 要約と状態を同じ snapshot から作り、常駐プロセスへの問い合わせを 1 回にする。
    func report() async -> (summary: PerchToolSummary, status: [PerchToolStatusItem]) {
        let snapshot = try? await backend.snapshot()
        return (Self.summary(from: snapshot), Self.status(from: snapshot))
    }

    private static func summary(from snapshot: VPNAccessSnapshot?) -> PerchToolSummary {
        guard let snapshot else {
            return PerchToolSummary(
                symbol: "exclamationmark.triangle",
                text: "常駐プロセスに接続できません",
                detail: "VPN Access を開いて、常駐プロセスを有効にしてください"
            )
        }
        let values = [
            "ssid": snapshot.wifi.ssid ?? "",
            "location": snapshot.location.rawValue,
        ]
        let rules = snapshot.config.rules.filter { !$0.service.isEmpty }
        guard !rules.isEmpty else {
            return PerchToolSummary(symbol: "shield.slash", text: "ルールが未設定", values: values)
        }

        var services: [String] = []
        for rule in rules where !services.contains(rule.service) {
            services.append(rule.service)
        }
        let connected = services.filter { snapshot.status(of: $0) == .connected }
        let needing = rules.filter { snapshot.judgement(for: $0) == .needed }
        // どの状態も短い 1 語にそろえる。SSID やルールの内訳は詳細とダッシュボードの行に出す。
        let text = if !connected.isEmpty {
            "\(connected.joined(separator: "・")) 接続中"
        } else if snapshot.wifi == .unknown {
            VPNJudgement.unknown.label
        } else if needing.isEmpty {
            VPNJudgement.notNeeded.label
        } else {
            VPNJudgement.needed.label
        }
        return PerchToolSummary(
            symbol: !connected.isEmpty ? "lock.shield.fill" : snapshot.wifi == .unknown ? "questionmark.diamond" : needing.isEmpty ? "checkmark.shield" : "exclamationmark.shield",
            text: text,
            detail: "SSID: \(Self.ssidText(snapshot))",
            actions: services.map { service in
                snapshot.status(of: service) == .connected
                    ? PerchToolAction(id: "disconnect:\(service)", title: "\(service) を切断")
                    : PerchToolAction(id: "connect:\(service)", title: "\(service) に接続")
            },
            values: values
        )
    }

    private static func status(from snapshot: VPNAccessSnapshot?) -> [PerchToolStatusItem] {
        guard let snapshot else {
            return [PerchToolStatusItem(label: "常駐プロセス", value: "接続できません", symbol: "exclamationmark.triangle", tone: .bad)]
        }
        var items = [
            PerchToolStatusItem(
                id: "ssid",
                label: "SSID",
                value: Self.ssidText(snapshot),
                symbol: "wifi",
                tone: snapshot.wifi == .unknown ? .warning : .neutral
            ),
        ]
        let rules = snapshot.config.rules.filter { !$0.service.isEmpty }
        if !rules.isEmpty {
            let results = rules.map(snapshot.judgement)
            let needsVPN = results.contains(.needed)
            let value = rules.count == 1
                ? results[0].label
                : zip(rules, results).map { "\($0.title): \($1.label)" }.joined(separator: "・")
            items.append(PerchToolStatusItem(
                id: "judgement",
                label: "判定",
                value: value,
                symbol: needsVPN ? "exclamationmark.shield" : results.contains(.unknown) ? "questionmark.diamond" : "checkmark.shield",
                tone: needsVPN || results.contains(.unknown) ? .warning : .good
            ))
        }
        var services: [String] = []
        for rule in rules where !services.contains(rule.service) {
            services.append(rule.service)
        }
        if !services.isEmpty {
            let statuses = services.map { snapshot.status(of: $0) }
            let anyConnected = statuses.contains(.connected)
            let value = services.count == 1
                ? statuses[0].label
                : zip(services, statuses).map { "\($0): \($1.label)" }.joined(separator: "・")
            items.append(PerchToolStatusItem(
                id: "connection",
                label: "接続状態",
                value: value,
                symbol: anyConnected ? "network" : "network.slash",
                tone: anyConnected ? .good : .neutral
            ))
        }
        return items
    }

    /// 常駐プロセスが知らせてくる変化を、そのまま Perch に伝える。
    func changes() -> AsyncStream<Void>? {
        AsyncStream { continuation in
            let task = Task {
                for await _ in VPNAccessChanges.keepStreaming() {
                    continuation.yield(())
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func perform(_ actionID: String) async throws {
        let parts = actionID.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, ["connect", "disconnect"].contains(parts[0]) else {
            throw PerchToolError("知らない操作: \(actionID)")
        }
        let connect = parts[0] == "connect"
        guard try await backend.setConnected(connect, service: parts[1]) else {
            throw PerchToolError(connect ? "\(parts[1]) に接続できませんでした" : "\(parts[1]) を切断できませんでした")
        }
    }

    private static func ssidText(_ snapshot: VPNAccessSnapshot) -> String {
        switch snapshot.wifi {
        case .unknown: snapshot.location == .denied ? "読めない（位置情報が未許可）" : "読めない"
        case .disconnected: "Wi-Fi 未接続"
        case .connected(let ssid): ssid
        }
    }

    /// `--check <URL>` の結果。URL に合うルールで VPN が要るかを返す。
    func check(url: String?) async throws -> VPNAccessCheck {
        let snapshot = try await backend.snapshot()
        guard let rule = snapshot.config.rule(for: url), !rule.service.isEmpty else {
            return VPNAccessCheck(rule: "", service: "", ssid: snapshot.wifi.ssid ?? "", needsVPN: false, status: "")
        }
        return VPNAccessCheck(
            rule: rule.title,
            service: rule.service,
            ssid: snapshot.wifi.ssid ?? "",
            // 分からないときは、つなげて損はないので VPN を使う側に倒す（CLI がつなぐかの判断に使う）。
            needsVPN: snapshot.judgement(for: rule) != .notNeeded,
            status: snapshot.status(of: rule.service).rawValue
        )
    }
}

struct VPNAccessCheck: Codable, Sendable {
    var rule: String
    var service: String
    var ssid: String
    var needsVPN: Bool
    var status: String

    enum CodingKeys: String, CodingKey {
        case rule, service, ssid, status
        case needsVPN = "needs_vpn"
    }
}
