import CoreWLAN
import Foundation
import SystemConfiguration

/// Wi-Fi の状態。SSID が読めないことは「つながっていない」とは限らない（位置情報が未許可、起動直後など）。
enum WiFiState: Codable, Hashable {
    case unknown
    case disconnected
    case connected(ssid: String)

    var ssid: String? {
        if case .connected(let ssid) = self { ssid } else { nil }
    }
}

enum WiFi {
    /// SSID は位置情報サービスを許可したアプリ（とその常駐プロセス）でないと読めない。
    static func current() -> WiFiState {
        guard let interface = CWWiFiClient.shared().interface() else { return .disconnected }
        if let ssid = interface.ssid() { return .connected(ssid: ssid) }
        // チャンネルがあればどこかにつながっている。SSID を読めないだけなので、分からないとする。
        return interface.wlanChannel() == nil ? .disconnected : .unknown
    }
}

enum VPNStatus: String, Codable {
    case connected, connecting, disconnecting, disconnected, unknown

    init(_ status: SCNetworkConnectionStatus) {
        switch status {
        case .connected: self = .connected
        case .connecting: self = .connecting
        case .disconnecting: self = .disconnecting
        case .disconnected: self = .disconnected
        default: self = .unknown
        }
    }

    var label: String {
        switch self {
        case .connected: "接続中"
        case .connecting: "接続しています"
        case .disconnecting: "切断しています"
        case .disconnected: "未接続"
        case .unknown: "不明"
        }
    }
}

struct VPNService: Hashable {
    let id: String
    let name: String
}

enum VPNServices {
    private static let vpnTypes: Set<String> = [
        kSCNetworkInterfaceTypePPP as String,
        kSCNetworkInterfaceTypeL2TP as String,
        kSCNetworkInterfaceTypeIPSec as String,
        "VPN",
    ]

    static func all() -> [VPNService] {
        guard let prefs = SCPreferencesCreate(nil, "VPN Access" as CFString, nil),
              let services = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService]
        else { return [] }
        return services.compactMap { service in
            guard let interface = SCNetworkServiceGetInterface(service),
                  let type = SCNetworkInterfaceGetInterfaceType(interface) as String?,
                  vpnTypes.contains(type),
                  let id = SCNetworkServiceGetServiceID(service) as String?,
                  let name = SCNetworkServiceGetName(service) as String?
            else { return nil }
            return VPNService(id: id, name: name)
        }
        .sorted { $0.name < $1.name }
    }

    static func setConnected(_ connected: Bool, service name: String) async -> Bool {
        guard let service = all().first(where: { $0.name == name }) else { return false }
        return await VPNConnections.shared.setConnected(connected, service: service)
    }
}

/// SCNetworkConnection は、作った直後の状態の問い合わせに 2 秒ほどかかる。プロセスの中で作り置きして使い回す。
actor VPNConnections {
    static let shared = VPNConnections()

    private var connections: [String: SCNetworkConnection] = [:]

    func status(of service: VPNService) -> VPNStatus {
        guard let connection = connection(for: service) else { return .unknown }
        return VPNStatus(SCNetworkConnectionGetStatus(connection))
    }

    func setConnected(_ connected: Bool, service: VPNService) -> Bool {
        guard let connection = connection(for: service) else { return false }
        return connected
            // linger が false だと、つないだプロセス（CLI など）が終わると切れる。
            ? SCNetworkConnectionStart(connection, nil, true)
            : SCNetworkConnectionStop(connection, true)
    }

    private func connection(for service: VPNService) -> SCNetworkConnection? {
        if let connection = connections[service.id] { return connection }
        let connection = SCNetworkConnectionCreateWithServiceID(nil, service.id as CFString, nil, nil)
        connections[service.id] = connection
        return connection
    }
}
