import Foundation
import PerchKit

enum VPNAccessAgent {
    @MainActor
    static func run() -> Never {
        PerchAgent.run(
            machServiceName: VPNAccessAgentInfo.machServiceName,
            interface: VPNAccessAgentXPC.self,
            exportedObject: AgentService(),
            onStart: {
                _ = LocationAccess.shared
                ChangeWatcher.shared.start()
            }
        )
    }
}

private final class AgentService: NSObject, VPNAccessAgentXPC {
    private let backend = LocalBackend(knownStatuses: { await ChangeWatcher.shared.statuses })

    func subscribe(reply: @escaping (Bool) -> Void) {
        guard let connection = NSXPCConnection.current() else { return reply(false) }
        // 呼んできた接続に、知らせる先（相手が公開している VPNAccessObserverXPC）を結び付ける。
        connection.remoteObjectInterface = NSXPCInterface(with: VPNAccessObserverXPC.self)
        guard let observer = connection.remoteObjectProxyWithErrorHandler({ _ in }) as? VPNAccessObserverXPC else { return reply(false) }
        let id = ObjectIdentifier(connection)
        connection.invalidationHandler = {
            Task { @MainActor in ChangeWatcher.shared.removeObserver(id) }
        }
        Task { @MainActor in
            ChangeWatcher.shared.addObserver(observer, id: id)
            reply(true)
        }
    }

    func config(reply: @escaping (Data?, String?) -> Void) {
        Task {
            do {
                reply(try JSONEncoder().encode(try await backend.config()), nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }

    func snapshot(reply: @escaping (Data?, String?) -> Void) {
        Task {
            do {
                reply(try JSONEncoder().encode(try await backend.snapshot()), nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }

    func save(_ config: Data, reply: @escaping (String?) -> Void) {
        Task {
            do {
                try await backend.save(try JSONDecoder().decode(VPNAccessConfig.self, from: config))
                reply(nil)
            } catch {
                reply(error.localizedDescription)
            }
        }
    }

    func setConnected(_ connected: Bool, service: String, reply: @escaping (Bool) -> Void) {
        Task {
            reply((try? await backend.setConnected(connected, service: service)) ?? false)
        }
    }
}
