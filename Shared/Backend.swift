import Foundation
import PerchKit

struct VPNAccessSnapshot: Codable {
    var config: VPNAccessConfig
    var wifi: WiFiState
    var location: LocationState
    var services: [String]
    var statuses: [String: VPNStatus]

    func status(of service: String) -> VPNStatus {
        statuses[service] ?? .unknown
    }

    func judgement(for rule: VPNAccessRule) -> VPNJudgement {
        let needsVPN: Bool
        switch wifi {
        case .unknown: return .unknown
        case .disconnected: needsVPN = true
        case .connected(let ssid): needsVPN = rule.needsVPN(onSSID: ssid)
        }
        guard needsVPN else { return .notNeeded }
        return status(of: rule.service) == .connected ? .connected : .needed
    }
}

/// ルールの判定。分からないときは「必要」とも「不要」とも言わない。
enum VPNJudgement {
    /// SSID と VPN の状態をまだ読んでいない。
    case checking
    /// SSID を読めない（位置情報が未許可、読み取り前など）。
    case unknown
    case notNeeded
    case needed
    /// VPN が必要で、つながっている。
    case connected

    var label: String {
        switch self {
        case .checking: "確認中"
        case .unknown: "判定できません"
        case .notNeeded: "VPN 不要"
        case .needed: "VPN が必要"
        case .connected: "VPN 接続中"
        }
    }
}

/// サンドボックスの拡張は SSID を読めないので、拡張は常駐プロセス経由（`AgentBackend`）で扱う。
protocol VPNAccessBackend: Sendable {
    /// 設定だけを読む。snapshot と違い SSID や位置情報の許可を待たないので、すぐ返る。
    func config() async throws -> VPNAccessConfig
    func snapshot() async throws -> VPNAccessSnapshot
    func save(_ config: VPNAccessConfig) async throws
    func setConnected(_ connected: Bool, service: String) async throws -> Bool
}

struct LocalBackend: VPNAccessBackend {
    func config() async throws -> VPNAccessConfig {
        VPNAccessConfigStore.load()
    }

    func snapshot() async throws -> VPNAccessSnapshot {
        await LocationAccess.shared.waitUntilKnown()
        let services = VPNServices.all()
        return VPNAccessSnapshot(
            config: VPNAccessConfigStore.load(),
            wifi: WiFi.current(),
            location: await LocationAccess.shared.state,
            services: services.map(\.name),
            statuses: Dictionary(services.map { ($0.name, VPNServices.status(of: $0)) }, uniquingKeysWith: { first, _ in first })
        )
    }

    func save(_ config: VPNAccessConfig) async throws {
        try VPNAccessConfigStore.save(config)
    }

    func setConnected(_ connected: Bool, service: String) async throws -> Bool {
        VPNServices.setConnected(connected, service: service)
    }
}

// MARK: - 常駐プロセス

enum VPNAccessAgentInfo {
    static let machServiceName = "com.shsw228.vpnaccess.agent"
    static let plistName = "com.shsw228.vpnaccess.agent.plist"
}

@objc protocol VPNAccessAgentXPC {
    func config(reply: @escaping (Data?, String?) -> Void)
    func snapshot(reply: @escaping (Data?, String?) -> Void)
    func save(_ config: Data, reply: @escaping (String?) -> Void)
    func setConnected(_ connected: Bool, service: String, reply: @escaping (Bool) -> Void)
}

struct AgentUnavailableError: LocalizedError {
    var errorDescription: String? {
        "VPN Access の常駐プロセスに接続できません。VPN Access を開いて、常駐プロセスを有効にしてください。"
    }
}

struct AgentBackend: VPNAccessBackend {
    func config() async throws -> VPNAccessConfig {
        let data: Data = try await call { proxy, resume in
            proxy.config { data, error in
                if let data { resume(.success(data)) } else { resume(.failure(AgentError(message: error))) }
            }
        }
        return try JSONDecoder().decode(VPNAccessConfig.self, from: data)
    }

    func snapshot() async throws -> VPNAccessSnapshot {
        let data: Data = try await call { proxy, resume in
            proxy.snapshot { data, error in
                if let data { resume(.success(data)) } else { resume(.failure(AgentError(message: error))) }
            }
        }
        return try JSONDecoder().decode(VPNAccessSnapshot.self, from: data)
    }

    func save(_ config: VPNAccessConfig) async throws {
        let data = try JSONEncoder().encode(config)
        let _: Void = try await call { proxy, resume in
            proxy.save(data) { error in
                if let error { resume(.failure(AgentError(message: error))) } else { resume(.success(())) }
            }
        }
    }

    func setConnected(_ connected: Bool, service: String) async throws -> Bool {
        try await call { proxy, resume in
            proxy.setConnected(connected, service: service) { resume(.success($0)) }
        }
    }

    private struct AgentError: LocalizedError {
        let message: String?
        var errorDescription: String? { message ?? "常駐プロセスでエラーが起きました" }
    }

    private let connection = PerchAgentConnection<VPNAccessAgentXPC>(
        machServiceName: VPNAccessAgentInfo.machServiceName,
        interface: VPNAccessAgentXPC.self
    )

    private func call<T: Sendable>(
        _ body: (VPNAccessAgentXPC, @escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        do {
            return try await connection.call(body)
        } catch is PerchAgentUnavailableError {
            throw AgentUnavailableError()
        }
    }
}
