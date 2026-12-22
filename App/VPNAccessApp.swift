import AppKit
import PerchKit
import ServiceManagement
import SwiftUI

@main
enum Entry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--agent") {
            VPNAccessAgent.run()
        }
        PerchAgent.registerIfNeeded(plistName: VPNAccessAgentInfo.plistName)
        if arguments.contains("--register-agent") {
            exit(0)
        }
        if arguments.contains("--summary") || arguments.contains("--perform") || arguments.contains("--check") {
            LocationAccess.shared.requestIfNeeded()
            let provider = VPNAccessProvider(backend: LocalBackend())
            if let index = arguments.firstIndex(of: "--check") {
                let url = arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
                PerchToolCLI.respond { try await provider.check(url: url) }
            }
            PerchToolCLI.handle(arguments, provider: provider)
        }
        VPNAccessApp.main()
    }
}

struct VPNAccessApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("VPN Access", id: "main") {
            VPNAccessSettingsView(backend: LocalBackend()) {
                AgentSection()
            }
            .frame(width: 440)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { LocationAccess.shared.requestIfNeeded() }
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // CLI・常駐プロセスとして起動したときに Dock に出さないよう LSUIElement にしてあるので、画面を出すときだけ通常のアプリにする。
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

struct AgentSection: View {
    private let service = SMAppService.agent(plistName: VPNAccessAgentInfo.plistName)
    @State private var status: SMAppService.Status = .notRegistered
    @State private var errorMessage: String?

    var body: some View {
        Section("常駐プロセス") {
            LabeledContent("状態") {
                Text(label)
            }
            HStack {
                if status == .enabled {
                    Button("無効にする") { change { try PerchAgent.setEnabled(false, plistName: VPNAccessAgentInfo.plistName) } }
                } else {
                    Button("有効にする") { change { try PerchAgent.setEnabled(true, plistName: VPNAccessAgentInfo.plistName) } }
                }
                if status == .requiresApproval {
                    Button("ログイン項目を開く") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            Text("Perch の画面とメニューは、常駐プロセスを通して SSID と VPN を扱います。常駐プロセスは問い合わせがあったときだけ起動します。既定で有効で、無効にすると自動では有効に戻しません。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
        }
        .onAppear { status = service.status }
    }

    private var label: String {
        switch status {
        case .enabled: "有効"
        case .requiresApproval: "ログイン項目での許可待ち"
        case .notRegistered: "無効"
        case .notFound: "見つからない"
        @unknown default: "不明"
        }
    }

    private func change(_ action: () throws -> Void) {
        do {
            try action()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        status = service.status
    }
}
