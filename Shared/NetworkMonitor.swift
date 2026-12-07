import Foundation
import Combine
import Network

/// 全局网络状态：蜂窝 / IPv6 / 低数据(昂贵) / 是否联网。
/// 界面用来显示状态、决定是否允许蜂窝上传、提示无法连家里服务器。
final class NetworkMonitor: NSObject, ObservableObject {
    static let shared = NetworkMonitor()

    @Published private(set) var isConnected = true
    @Published private(set) var isCellular = false
    @Published private(set) var hasIPv6 = false
    @Published private(set) var isExpensive = false

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "iphoneDrive.networkMonitor")

    private override init() {
        super.init()
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = (path.status == .satisfied)
            let cellular = path.usesInterfaceType(.cellular)
            let v6 = path.supportsIPv6
            let expensive = path.isExpensive || path.isConstrained
            DispatchQueue.main.async {
                guard let self else { return }
                self.isConnected = connected
                self.isCellular = cellular
                self.hasIPv6 = v6
                self.isExpensive = expensive
            }
        }
        monitor.start(queue: queue)
    }
}
