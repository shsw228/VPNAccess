import CoreWLAN
import Foundation
import SystemConfiguration

/// 常駐プロセスで、SSID・VPN の接続状態・位置情報の許可・設定の変化を見張り、つないでいる相手に知らせる。
@MainActor
final class ChangeWatcher: NSObject {
    static let shared = ChangeWatcher()

    private var observers: [ObjectIdentifier: VPNAccessObserverXPC] = [:]
    private var connections: [(SCNetworkConnection, ServiceBox)] = []
    /// VPN ごとの接続状態。変わったら知らせで届くので、問い合わせずに覚えておく。
    private(set) var statuses: [String: VPNStatus] = [:]

    /// コールバックに渡す、どの VPN の知らせかの印。
    private final class ServiceBox {
        let name: String
        init(name: String) { self.name = name }
    }
    private var configSource: DispatchSourceFileSystemObject?

    func addObserver(_ observer: VPNAccessObserverXPC, id: ObjectIdentifier) {
        observers[id] = observer
    }

    func removeObserver(_ id: ObjectIdentifier) {
        observers[id] = nil
    }

    func start() {
        let client = CWWiFiClient.shared()
        client.delegate = self
        try? client.startMonitoringEvent(with: .ssidDidChange)
        try? client.startMonitoringEvent(with: .linkDidChange)

        for service in VPNServices.all() {
            let box = ServiceBox(name: service.name)
            var context = SCNetworkConnectionContext(
                version: 0, info: Unmanaged.passUnretained(box).toOpaque(), retain: nil, release: nil, copyDescription: nil
            )
            guard let connection = SCNetworkConnectionCreateWithServiceID(nil, service.id as CFString, { _, status, info in
                guard let info else { return }
                let name = Unmanaged<ServiceBox>.fromOpaque(info).takeUnretainedValue().name
                let status = VPNStatus(status)
                Task { @MainActor in ChangeWatcher.shared.update(status, of: name) }
            }, &context) else { continue }
            SCNetworkConnectionScheduleWithRunLoop(connection, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            connections.append((connection, box))
            statuses[service.name] = VPNStatus(SCNetworkConnectionGetStatus(connection))
        }

        NotificationCenter.default.addObserver(forName: LocationAccess.didChange, object: nil, queue: .main) { _ in
            Task { @MainActor in ChangeWatcher.shared.notify() }
        }

        // 設定はアトミックに書き換えるので、ファイルではなくフォルダの変化を見る。
        let directory = VPNAccessConfigStore.url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.path, O_EVTONLY)
        if descriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
            source.setEventHandler { Task { @MainActor in ChangeWatcher.shared.notify() } }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            configSource = source
        }
    }

    private func update(_ status: VPNStatus, of name: String) {
        statuses[name] = status
        notify()
    }

    private func notify() {
        for observer in observers.values {
            observer.didChange()
        }
    }
}

extension ChangeWatcher: CWEventDelegate {
    nonisolated func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor in self.notify() }
    }

    nonisolated func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor in self.notify() }
    }
}
