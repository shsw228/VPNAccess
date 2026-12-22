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
            "ssid": snapshot.ssid ?? "",
            "location": snapshot.locationAuthorized ? "authorized" : "denied",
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
        let needing = rules.filter { $0.needsVPN(onSSID: snapshot.ssid) && !connected.contains($0.service) }
        let text = if !connected.isEmpty {
            "\(connected.joined(separator: "・")) 接続中"
        } else if needing.isEmpty {
            "VPN 不要（\(snapshot.ssid ?? "")）"
        } else {
            "VPN が必要: \(needing.map(\.title).joined(separator: "・"))"
        }
        return PerchToolSummary(
            symbol: !connected.isEmpty ? "lock.shield.fill" : needing.isEmpty ? "checkmark.shield" : "exclamationmark.shield",
            text: text,
            detail: snapshot.ssid.map { "SSID: \($0)" } ?? "SSID: 読めない／Wi-Fi 未接続",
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
                value: snapshot.ssid ?? (snapshot.locationAuthorized ? "Wi-Fi 未接続" : "読めない（位置情報が未許可）"),
                symbol: "wifi",
                tone: snapshot.ssid == nil && !snapshot.locationAuthorized ? .warning : .neutral
            ),
        ]
        let rules = snapshot.config.rules.filter { !$0.service.isEmpty }
        if !rules.isEmpty {
            func judgement(_ rule: VPNAccessRule) -> (text: String, needsVPN: Bool) {
                guard rule.needsVPN(onSSID: snapshot.ssid) else { return ("VPN 不要", false) }
                return snapshot.status(of: rule.service) == .connected ? ("VPN 接続中", false) : ("VPN が必要", true)
            }
            let results = rules.map(judgement)
            let needsVPN = results.contains { $0.needsVPN }
            let value = rules.count == 1
                ? results[0].text
                : zip(rules, results).map { "\($0.title): \($1.text)" }.joined(separator: "・")
            items.append(PerchToolStatusItem(
                id: "judgement",
                label: "判定",
                value: value,
                symbol: needsVPN ? "exclamationmark.shield" : "checkmark.shield",
                tone: needsVPN ? .warning : .good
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

    /// `--check <URL>` の結果。URL に合うルールで VPN が要るかを返す。
    func check(url: String?) async throws -> VPNAccessCheck {
        let snapshot = try await backend.snapshot()
        guard let rule = snapshot.config.rule(for: url), !rule.service.isEmpty else {
            return VPNAccessCheck(rule: "", service: "", ssid: snapshot.ssid ?? "", needsVPN: false, status: "")
        }
        return VPNAccessCheck(
            rule: rule.title,
            service: rule.service,
            ssid: snapshot.ssid ?? "",
            needsVPN: rule.needsVPN(onSSID: snapshot.ssid),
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
