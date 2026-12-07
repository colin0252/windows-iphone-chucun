import Foundation

/// File Provider 扩展的服务器配置。
/// 同时编码进 domain identifier，即使签名工具没给 App Groups 授权，扩展也能拿到配置。
struct ExtensionConfig: Codable {
    var name: String
    var lanURL: String
    var publicURL: String
    var username: String
    var password: String

    /// 扩展优先用公网（出门也能用）；没配公网则用 LAN。
    var primaryURLString: String {
        publicURL.isEmpty ? lanURL : publicURL
    }

    private static let prefix = "ipd2|"

    static func makeDomainIdentifier(name: String, lanURL: String, publicURL: String,
                                     username: String, password: String) -> String {
        let config = ExtensionConfig(name: name, lanURL: lanURL, publicURL: publicURL,
                                     username: username, password: password)
        guard let data = try? JSONEncoder().encode(config) else { return prefix }
        var encoded = data.base64EncodedString()
        encoded = encoded.replacingOccurrences(of: "+", with: "-")
        encoded = encoded.replacingOccurrences(of: "/", with: "_")
        encoded = encoded.replacingOccurrences(of: "=", with: "")
        return prefix + encoded
    }

    static func decode(domainIdentifier: String) -> ExtensionConfig? {
        guard domainIdentifier.hasPrefix(prefix) else { return nil }
        var encoded = String(domainIdentifier.dropFirst(prefix.count))
        encoded = encoded.replacingOccurrences(of: "-", with: "+")
        encoded = encoded.replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 {
            encoded += "="
        }
        guard let data = Data(base64Encoded: encoded) else { return nil }
        return try? JSONDecoder().decode(ExtensionConfig.self, from: data)
    }
}

/// 主 App 与扩展共用的 App Group 存储（签名不支持 App Group 时自动忽略）。
enum SharedStore {
    static let appGroup = "group.com.colin.iphonedrive"
    private static let configsKey = "fileProviderConfigs"

    private static var defaults: UserDefaults? {
        UserDefaults(suiteName: appGroup)
    }

    static func saveConfig(_ config: ExtensionConfig, domainID: String) {
        guard let defaults = defaults else { return }
        var dictionary = defaults.dictionary(forKey: configsKey) as? [String: String] ?? [:]
        if let data = try? JSONEncoder().encode(config),
           let text = String(data: data, encoding: .utf8) {
            dictionary[domainID] = text
        }
        defaults.set(dictionary, forKey: configsKey)
    }

    static func loadConfig(domainID: String) -> ExtensionConfig? {
        guard let defaults = defaults,
              let dictionary = defaults.dictionary(forKey: configsKey) as? [String: String],
              let text = dictionary[domainID] else { return nil }
        return try? JSONDecoder().decode(ExtensionConfig.self, from: Data(text.utf8))
    }

    static func removeConfig(domainID: String) {
        guard let defaults = defaults else { return }
        var dictionary = defaults.dictionary(forKey: configsKey) as? [String: String] ?? [:]
        dictionary.removeValue(forKey: domainID)
        defaults.set(dictionary, forKey: configsKey)
    }
}
