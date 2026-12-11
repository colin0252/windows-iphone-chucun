import Foundation
import Combine
import UIKit

/// 后台上传器：用 background URLSession，锁屏/切后台也能继续传。
/// 任务持久化到磁盘，App 重启后自动续传；进度通过 @Published 暴露。
final class BackgroundUploader: NSObject, ObservableObject {
    static let shared = BackgroundUploader()

    struct Job: Codable, Identifiable {
        var id: String
        var name: String
        var remoteURL: String
        var localPath: String
        var auth: String
        var createdAt: Date
    }

    struct Item: Identifiable {
        let id: String
        let name: String
        var progress: Double
        var state: String        // 等待 / 上传中 / 完成 / 失败
        var message: String?
    }

    @Published private(set) var items: [Item] = []

    private var session: URLSession!
    private var pending: [Job] = []
    private var activeJobs: Set<String> = []
    private var backgroundCompletion: (() -> Void)?
    private let fileURL: URL

    private override init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        fileURL = support.appendingPathComponent("backgroundUploads.json")
        super.init()
        loadPending()
        let config = URLSessionConfiguration.background(withIdentifier: "com.colin.iphoneDrive.upload")
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        rebuildItemsFromPending()
    }

    // MARK: 对外

    func enqueue(localURL: URL, remotePath: String, profile: ServerProfile, baseURL: URL, name: String) {
        let remote = baseURL.appendingPathComponent(remotePath).absoluteString
        let raw = "\(profile.username):\(profile.password)"
        let auth = "Basic " + Data(raw.utf8).base64EncodedString()
        let job = Job(id: UUID().uuidString,
                      name: name,
                      remoteURL: remote,
                      localPath: localURL.path,
                      auth: auth,
                      createdAt: Date())
        pending.append(job)
        savePending()
        items.insert(Item(id: job.id, name: job.name, progress: 0, state: "等待", message: nil), at: 0)
        start(job)
    }

    func clearFinished() {
        items.removeAll { $0.state == "完成" || $0.state == "失败" }
    }

    func setBackgroundCompletion(_ handler: (() -> Void)?) {
        backgroundCompletion = handler
    }

    private func start(_ job: Job) {
        guard FileManager.default.fileExists(atPath: job.localPath),
              let url = URL(string: job.remoteURL) else {
            markFailed(job.id, "本地文件或地址无效")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(job.auth, forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let task = session.uploadTask(with: request, fromFile: URL(fileURLWithPath: job.localPath))
        task.taskDescription = job.id
        activeJobs.insert(job.id)
        updateItem(job.id) { $0.state = "上传中" }
        task.resume()
    }

    private func rebuildItemsFromPending() {
        for job in pending {
            if !items.contains(where: { $0.id == job.id }) {
                items.append(Item(id: job.id, name: job.name, progress: 0, state: "等待", message: nil))
            }
        }
        // 重启后续传未完成任务
        for job in pending {
            start(job)
        }
    }

    // MARK: 状态

    private func updateItem(_ id: String, _ change: @escaping (inout Item) -> Void) {
        DispatchQueue.main.async {
            guard let index = self.items.firstIndex(where: { $0.id == id }) else { return }
            change(&self.items[index])
        }
    }

    private func markFailed(_ id: String, _ message: String) {
        removePending(id)
        updateItem(id) {
            $0.state = "失败"
            $0.message = message
        }
    }

    private func removePending(_ id: String) {
        pending.removeAll { $0.id == id }
        activeJobs.remove(id)
        savePending()
    }

    // MARK: 持久化

    private func loadPending() {
        guard let data = try? Data(contentsOf: fileURL),
              let jobs = try? JSONDecoder().decode([Job].self, from: data) else { return }
        pending = jobs.filter { FileManager.default.fileExists(atPath: $0.localPath) }
    }

    private func savePending() {
        if let data = try? JSONEncoder().encode(pending) {
            try? data.write(to: fileURL)
        }
    }
}

extension BackgroundUploader: URLSessionDelegate, URLSessionTaskDelegate {
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard let id = task.taskDescription, totalBytesExpectedToSend > 0 else { return }
        let value = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        updateItem(id) { $0.progress = value; $0.state = "上传中" }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription else { return }
        let code = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        if let error {
            markFailed(id, error.localizedDescription)
            return
        }
        if code == 401 || code == 403 {
            markFailed(id, "账号或密码错误（\(code)）")
            return
        }
        if code >= 200 && code < 300 {
            let localPath = pending.first(where: { $0.id == id })?.localPath
            removePending(id)
            updateItem(id) { $0.state = "完成"; $0.progress = 1 }
            // 清理临时文件
            if let localPath {
                try? FileManager.default.removeItem(atPath: localPath)
            }
        } else {
            markFailed(id, "服务器返回 \(code)")
        }
    }
}
