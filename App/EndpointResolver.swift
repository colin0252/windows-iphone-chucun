import Foundation

struct ResolvedEndpoint {
    let url: URL
    let isLAN: Bool
}

/// 端点探测：优先 LAN（1 秒超时），失败再试公网（8 秒）。
/// 只缓存“成功”的结果（30 秒）；失败不缓存 —— 否则网络刚切（WiFi↔蜂窝）时会连续 30 秒全失败。
actor EndpointResolver {
    static let shared = EndpointResolver()

    private struct CacheEntry {
        let endpoint: ResolvedEndpoint
        let date: Date
    }

    private var cache: [UUID: CacheEntry] = [:]
    private let ttl: TimeInterval = 30

    func resolve(_ profile: ServerProfile) async -> ResolvedEndpoint? {
        if let entry = cache[profile.id], Date().timeIntervalSince(entry.date) < ttl {
            return entry.endpoint
        }
        let result = await probe(profile)
        if let result {
            cache[profile.id] = CacheEntry(endpoint: result, date: Date())
        } else {
            cache[profile.id] = nil
        }
        return result
    }

    func invalidate(_ id: UUID) {
        cache[id] = nil
    }

    func invalidateAll() {
        cache.removeAll()
    }

    private func probe(_ profile: ServerProfile) async -> ResolvedEndpoint? {
        if let lan = URL(string: profile.lanURL), !profile.lanURL.isEmpty,
           await alive(lan, timeout: 1.0, profile: profile) {
            return ResolvedEndpoint(url: lan, isLAN: true)
        }
        if let pub = URL(string: profile.publicURL), !profile.publicURL.isEmpty,
           await alive(pub, timeout: 8.0, profile: profile) {
            return ResolvedEndpoint(url: pub, isLAN: false)
        }
        return nil
    }

    private func alive(_ base: URL, timeout: TimeInterval, profile: ServerProfile) async -> Bool {
        var request = URLRequest(url: base)
        request.httpMethod = "PROPFIND"
        request.timeoutInterval = timeout
        request.setValue("0", forHTTPHeaderField: "Depth")
        let raw = "\(profile.username):\(profile.password)"
        request.setValue("Basic " + Data(raw.utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            return code == 207 || code == 200 || code == 301 || code == 302
        } catch {
            return false
        }
    }
}
