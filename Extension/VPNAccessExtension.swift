import PerchKit
import ExtensionFoundation
import ExtensionKit
import SwiftUI

@main
struct VPNAccessExtension: PerchTool {
    @AppExtensionPoint.Bind
    var boundAppExtensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "com.shsw228.perch", name: "tool.v1")
    }

    var settings: some View {
        VPNAccessSettingsView(backend: AgentBackend(), backButton: .inline)
    }

    var provider: VPNAccessProvider {
        VPNAccessProvider(backend: AgentBackend())
    }
}
