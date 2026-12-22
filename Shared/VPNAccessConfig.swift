import Foundation

struct VPNAccessConfig: Codable, Equatable {
    var rules: [VPNAccessRule] = []

    init(rules: [VPNAccessRule] = []) {
        self.rules = rules
    }

    /// 上から最初に当てはまるルール。URL が無ければ最初のルール。
    func rule(for url: String?) -> VPNAccessRule? {
        guard let url, !url.isEmpty else { return rules.first }
        return rules.first { $0.matches(url) }
    }

    private enum CodingKeys: String, CodingKey {
        case rules, service, directSSIDs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let rules = try container.decodeIfPresent([VPNAccessRule].self, forKey: .rules) {
            self.rules = rules
        } else if let service = try container.decodeIfPresent(String.self, forKey: .service) {
            // ルールを入れる前の形式（VPN 1 つと VPN 不要の SSID）
            let ssids = try container.decodeIfPresent([String].self, forKey: .directSSIDs) ?? []
            rules = [VPNAccessRule(name: service, service: service, directSSIDs: ssids)]
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rules, forKey: .rules)
    }
}

struct VPNAccessRule: Codable, Equatable, Identifiable {
    var id = UUID()
    var name = ""
    /// `github.com/owner` のような前方一致。空ならどの URL にも当てはまる。
    var urls: [String] = []
    var service = ""
    var directSSIDs: [String] = []

    init(name: String = "", urls: [String] = [], service: String = "", directSSIDs: [String] = []) {
        self.name = name
        self.urls = urls
        self.service = service
        self.directSSIDs = directSSIDs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        urls = try container.decodeIfPresent([String].self, forKey: .urls) ?? []
        service = try container.decodeIfPresent(String.self, forKey: .service) ?? ""
        directSSIDs = try container.decodeIfPresent([String].self, forKey: .directSSIDs) ?? []
    }

    /// 名前が空なら対象の URL で呼ぶ（VPN の名前だと、VPN の接続状態の表示と区別がつかない）。
    var title: String {
        if !name.isEmpty { return name }
        return urls.isEmpty ? "すべての URL" : urls.joined(separator: "、")
    }

    func matches(_ url: String) -> Bool {
        guard !urls.isEmpty else { return true }
        let target = RepositoryURL.normalize(url)
        return urls.map(RepositoryURL.normalize).contains { !$0.isEmpty && (target == $0 || target.hasPrefix($0 + "/")) }
    }

    func needsVPN(onSSID ssid: String?) -> Bool {
        guard let ssid else { return true }
        return !directSSIDs.contains(ssid)
    }
}

enum RepositoryURL {
    /// `git@github.com:owner/repo.git`・`https://github.com/owner/repo`・`ssh://git@host:22/owner/repo` を `host/owner/repo` に揃える。
    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = s.range(of: "://") {
            s.removeSubrange(..<scheme.upperBound)
        }
        if let at = s[..<(s.firstIndex(of: "/") ?? s.endIndex)].lastIndex(of: "@") {
            s.removeSubrange(...at)
        }
        if let colon = s[..<(s.firstIndex(of: "/") ?? s.endIndex)].firstIndex(of: ":") {
            let rest = s[s.index(after: colon)...]
            let port = rest.prefix(while: \.isNumber)
            if !port.isEmpty, rest.dropFirst(port.count).first.map({ $0 == "/" }) ?? true {
                s.removeSubrange(colon..<rest.index(rest.startIndex, offsetBy: port.count))
            } else {
                s.replaceSubrange(colon...colon, with: "/")
            }
        }
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix(".git") { s.removeLast(4) }
        return s
    }
}

enum VPNAccessConfigStore {
    static var url: URL {
        URL.applicationSupportDirectory.appending(path: "VPN Access/config.json")
    }

    static func load() -> VPNAccessConfig {
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(VPNAccessConfig.self, from: data)
        else { return VPNAccessConfig() }
        return config
    }

    static func save(_ config: VPNAccessConfig) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(config).write(to: url, options: .atomic)
    }
}
