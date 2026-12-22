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
    /// VPN の接続状態の出どころ。常駐プロセスは、知らせで受け取って覚えている状態を渡す（問い合わせるとときどき 2 秒止まる）。
    var knownStatuses: (@Sendable () async -> [String: VPNStatus])?

    func config() async throws -> VPNAccessConfig {
        VPNAccessConfigStore.load()
    }

    func snapshot() async throws -> VPNAccessSnapshot {
        await LocationAccess.shared.waitUntilKnown()
        let services = VPNServices.all()
        var statuses = await knownStatuses?() ?? [:]
        for service in services where statuses[service.name] == nil {
            statuses[service.name] = await VPNConnections.shared.status(of: service)
        }
        return VPNAccessSnapshot(
            config: VPNAccessConfigStore.load(),
            wifi: WiFi.current(),
            location: await LocationAccess.shared.state,
            services: services.map(\.name),
            statuses: statuses
        )
    }

    func save(_ config: VPNAccessConfig) async throws {
        try VPNAccessConfigStore.save(config)
    }

    func setConnected(_ connected: Bool, service: String) async throws -> Bool {
        await VPNServices.setConnected(connected, service: service)
    }
}

// MARK: - 常駐プロセス

enum VPNAccessAgentInfo {
    static let machServiceName = "com.shsw228.vpnaccess.agent"
    static let plistName = "com.shsw228.vpnaccess.agent.plist"
}

@objc protocol VPNAccessAgentXPC {
    /// この接続に、SSID・VPN の接続状態・位置情報の許可・設定の変化を知らせてもらう。呼ぶ側は `VPNAccessObserverXPC` を公開しておく。
    func subscribe(reply: @escaping (Bool) -> Void)
    func config(reply: @escaping (Data?, String?) -> Void)
    func snapshot(reply: @escaping (Data?, String?) -> Void)
    func save(_ config: Data, reply: @escaping (String?) -> Void)
    func setConnected(_ connected: Bool, service: String, reply: @escaping (Bool) -> Void)
}

/// 常駐プロセスから、何かが変わるたびに呼ばれる。中身は snapshot を読み直して得る。
@objc protocol VPNAccessObserverXPC {
    func didChange()
}

enum VPNAccessChange: Sendable {
    /// つながった。つながるまでの変化は知らされないので、読み直す。
    case connected
    case changed
    /// つながりが切れた（常駐プロセスが無効、落ちた、など）。
    case disconnected
}

enum VPNAccessChanges {
    /// 常駐プロセスに変化を知らせてもらう。つながりが切れたら `.disconnected` を流して終わる。
    static func stream() -> AsyncStream<VPNAccessChange> {
        AsyncStream { continuation in
            let connection = NSXPCConnection(machServiceName: VPNAccessAgentInfo.machServiceName, options: [])
            connection.remoteObjectInterface = NSXPCInterface(with: VPNAccessAgentXPC.self)
            connection.exportedInterface = NSXPCInterface(with: VPNAccessObserverXPC.self)
            connection.exportedObject = Observer { continuation.yield(.changed) }
            let disconnected: @Sendable () -> Void = {
                continuation.yield(.disconnected)
                continuation.finish()
            }
            connection.interruptionHandler = disconnected
            connection.invalidationHandler = disconnected
            continuation.onTermination = { _ in connection.invalidate() }
            connection.resume()
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in disconnected() } as! VPNAccessAgentXPC
            proxy.subscribe { subscribed in
                if subscribed { continuation.yield(.connected) } else { disconnected() }
            }
        }
    }

    /// つながっていたのに切れたら（常駐プロセスが落ちた）、すぐつなぎ直す（launchd が起こす）。
    /// 最初からつながらない（常駐プロセスが無効など）ときは、つなぎ直さずに終わる。
    static func keepStreaming() -> AsyncStream<VPNAccessChange> {
        AsyncStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    var wasConnected = false
                    for await change in stream() {
                        if case .connected = change { wasConnected = true }
                        continuation.yield(change)
                    }
                    guard wasConnected else { break }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private final class Observer: NSObject, VPNAccessObserverXPC {
        private let changed: @Sendable () -> Void

        init(_ changed: @escaping @Sendable () -> Void) {
            self.changed = changed
        }

        func didChange() {
            changed()
        }
    }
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
