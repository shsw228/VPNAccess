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
            detail: snapshot.ssid.map { "Wi-Fi: \($0)" } ?? "Wi-Fi: 読めない／未接続",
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
                label: "Wi-Fi",
                value: snapshot.ssid ?? (snapshot.locationAuthorized ? "未接続" : "読めない（位置情報が未許可）"),
                symbol: "wifi",
                tone: snapshot.ssid == nil && !snapshot.locationAuthorized ? .warning : .neutral
            ),
        ]
        let rules = snapshot.config.rules.filter { !$0.service.isEmpty }
        for rule in rules {
            let connected = snapshot.status(of: rule.service) == .connected
            let item = if !rule.needsVPN(onSSID: snapshot.ssid) {
                PerchToolStatusItem(id: "rule:\(rule.id)", label: rule.title, value: "VPN 不要", symbol: "checkmark.shield", tone: .good)
            } else if connected {
                PerchToolStatusItem(id: "rule:\(rule.id)", label: rule.title, value: "\(rule.service) で接続中", symbol: "lock.shield.fill", tone: .good)
            } else {
                PerchToolStatusItem(id: "rule:\(rule.id)", label: rule.title, value: "VPN が必要", symbol: "exclamationmark.shield", tone: .warning)
            }
            items.append(item)
        }
        var services: [String] = []
        for rule in rules where !services.contains(rule.service) {
            services.append(rule.service)
        }
        for service in services {
            let status = snapshot.status(of: service)
            items.append(PerchToolStatusItem(
                id: "service:\(service)",
                label: service,
                value: status.label,
                symbol: status == .connected ? "network" : "network.slash",
                tone: status == .connected ? .good : .neutral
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
