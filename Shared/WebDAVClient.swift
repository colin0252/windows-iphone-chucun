import Foundation

// MARK: - 数据模型

struct RemoteEntry: Identifiable, Hashable {
    let path: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date?
    let etag: String

    var id: String { path }
}

enum WebDAVError: LocalizedError {
    case invalidURL
    case http(Int)
    case badResponse
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "服务器地址无效"
        case .http(let code):
            switch code {
            case 401:
                return "账号或密码错误（401）"
            case 403:
                return "服务器拒绝操作（403，可能是只读或权限限制）"
            case 404:
                return "路径不存在（404）"
            case 412:
                return "目标已存在（412）"
            case 405:
                return "服务器不支持该操作（405）"
            case 409:
                return "目标文件夹不存在（409）"
            case 507:
                return "服务器空间不足（507）"
            default:
                return "服务器返回 HTTP \(code)"
            }
        case .badResponse:
            return "服务器响应异常"
        case .cancelled:
            return "已取消"
        }
    }
}

// MARK: - WebDAV 客户端

struct WebDAVClient {
    let baseURL: URL
    let username: String
    let password: String

    init?(baseURLString: String, username: String, password: String) {
        var text = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.lowercased().hasPrefix("http://") && !text.lowercased().hasPrefix("https://") {
            text = "http://" + text
        }
        guard let url = URL(string: text), let host = url.host, !host.isEmpty else { return nil }
        self.baseURL = url
        self.username = username
        self.password = password
    }

    private var authorization: String {
        let raw = "\(username):\(password)"
        return "Basic " + Data(raw.utf8).base64EncodedString()
    }

    func url(for path: String) -> URL {
        var result = baseURL
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        for part in parts {
            result.appendPathComponent(String(part))
        }
        return result
    }

    private func makeRequest(_ method: String, path: String, directory: Bool = false) -> URLRequest {
        var target = url(for: path)
        if directory {
            let string = target.absoluteString
            if !string.hasSuffix("/"), let fixed = URL(string: string + "/") {
                target = fixed
            }
        }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    // MARK: 列表

    func list(_ path: String) async throws -> [RemoteEntry] {
        var request = makeRequest("PROPFIND", path: path, directory: true)
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.propfindBody.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.check(response)
        let parser = WebDAVXMLParser(basePath: baseURL.path, requestPath: path)
        return parser.parse(data).sorted {
            if $0.isDirectory != $1.isDirectory {
                return $0.isDirectory
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func entry(at path: String) async throws -> RemoteEntry? {
        let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalized.isEmpty else { return nil }
        let parent = (normalized as NSString).deletingLastPathComponent
        let entries = try await list(parent)
        return entries.first { $0.path == normalized }
    }

    // MARK: 上传 / 下载

    /// 下载：进度 + 断点续传（HTTP Range + .part）+ 长超时。
    /// 用经典 URLSessionDownloadDelegate 回调（不用 async download(for:)：它与 delegate 混用时临时文件会被系统删掉）。
    func download(path: String, to destination: URL, progress: ((Double) -> Void)? = nil) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partURL = destination.appendingPathExtension("part")

        var existingBytes: Int64 = 0
        if manager.fileExists(atPath: partURL.path),
           let attrs = try? manager.attributesOfItem(atPath: partURL.path),
           let number = attrs[.size] as? NSNumber {
            existingBytes = number.int64Value
        }

        var request = makeRequest("GET", path: path)
        request.timeoutInterval = 600
        if existingBytes > 0 {
            request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
        }

        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(URL, HTTPURLResponse?), Error>) in
            let delegate = DownloadProgressDelegate(onProgress: progress) { r in
                continuation.resume(with: r)
            }
            let configuration = URLSessionConfiguration.default
            configuration.waitsForConnectivity = true
            configuration.timeoutIntervalForRequest = 600
            configuration.timeoutIntervalForResource = 3600
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            delegate.attach(session)
            session.downloadTask(with: request).resume()
        }

        let temporary = result.0
        let code = result.1?.statusCode ?? 0

        if code == 416, manager.fileExists(atPath: partURL.path) {
            // Range 越界：.part 已经是完整文件
            try? manager.removeItem(at: temporary)
            if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            try manager.moveItem(at: partURL, to: destination)
            progress?(1.0)
            return
        }
        let resuming = (code == 206)
        if !resuming && code != 200 {
            try? manager.removeItem(at: temporary)
            throw WebDAVError.http(code)
        }
        if !resuming {
            existingBytes = 0
            try? manager.removeItem(at: partURL)
        }

        if manager.fileExists(atPath: partURL.path) {
            let out = try FileHandle(forWritingTo: partURL)
            defer { try? out.close() }
            try out.seekToEnd()
            let input = try FileHandle(forReadingFrom: temporary)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try out.write(contentsOf: chunk)
            }
            try? manager.removeItem(at: temporary)
        } else {
            try manager.moveItem(at: temporary, to: partURL)
        }

        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        try manager.moveItem(at: partURL, to: destination)
        progress?(1.0)
    }

    func upload(fileURL: URL, to path: String, progress: ((Double) -> Void)? = nil) async throws {
        var request = makeRequest("PUT", path: path)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let delegate = UploadProgressDelegate(onProgress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.upload(for: request, fromFile: fileURL)
        try Self.check(response)
    }

    // MARK: 目录与文件操作

    func createFolder(_ path: String) async throws {
        let request = makeRequest("MKCOL", path: path)
        let (_, response) = try await URLSession.shared.data(for: request)
        try Self.check(response)
    }

    func createFolderIfNeeded(_ path: String) async throws {
        do {
            try await createFolder(path)
        } catch {
            if let webdavError = error as? WebDAVError, case .http(405) = webdavError {
                return
            }
            throw error
        }
    }

    func move(from source: String, to destination: String) async throws {
        var request = makeRequest("MOVE", path: source)
        request.setValue(url(for: destination).absoluteString, forHTTPHeaderField: "Destination")
        // Overwrite: T 更宽松，避免部分 rclone/服务器在 F 时报异常
        request.setValue("T", forHTTPHeaderField: "Overwrite")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw WebDAVError.badResponse }
        if (200..<300).contains(http.statusCode) { return }
        throw WebDAVError.http(http.statusCode)
    }

    func delete(path: String, recursive: Bool = false) async throws {
        var request = makeRequest("DELETE", path: path)
        // 删除非空文件夹时需要 Depth: infinity；删除单个文件无害
        request.setValue(recursive ? "infinity" : "0", forHTTPHeaderField: "Depth")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw WebDAVError.badResponse }
        // 207 是部分成功（某些服务器删目录时返回），也当作已完成
        if (200..<300).contains(http.statusCode) || http.statusCode == 207 { return }
        throw WebDAVError.http(http.statusCode)
    }

    func testConnection() async throws -> Int {
        let entries = try await list("")
        return entries.count
    }

    // MARK: 工具

    private static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw WebDAVError.badResponse }
        guard (200..<300).contains(http.statusCode) else { throw WebDAVError.http(http.statusCode) }
    }

    private static let propfindBody = """
    <?xml version="1.0" encoding="utf-8" ?>
    <D:propfind xmlns:D="DAV:">
      <D:prop>
        <D:displayname/>
        <D:getcontentlength/>
        <D:getlastmodified/>
        <D:resourcetype/>
        <D:getetag/>
      </D:prop>
    </D:propfind>
    """
}

// MARK: - URLSession 上传进度

private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate {
    private let onProgress: ((Double) -> Void)?

    init(onProgress: ((Double) -> Void)?) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress?(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}

// MARK: - URLSession 下载进度

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate {
    private let onProgress: ((Double) -> Void)?
    private let onFinish: (Result<(URL, HTTPURLResponse?), Error>) -> Void
    private var session: URLSession?
    private var finished = false

    init(onProgress: ((Double) -> Void)?,
         onFinish: @escaping (Result<(URL, HTTPURLResponse?), Error>) -> Void) {
        self.onProgress = onProgress
        self.onFinish = onFinish
    }

    func attach(_ session: URLSession) { self.session = session }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let http = downloadTask.response as? HTTPURLResponse
        let safe = FileManager.default.temporaryDirectory
            .appendingPathComponent("dl-" + UUID().uuidString + ".tmp")
        do {
            try? FileManager.default.removeItem(at: safe)
            try FileManager.default.moveItem(at: location, to: safe)
            finish(.success((safe, http)))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }

    private func finish(_ result: Result<(URL, HTTPURLResponse?), Error>) {
        if finished { return }
        finished = true
        onFinish(result)
        session?.finishTasksAndInvalidate()
        session = nil
    }
}

// MARK: - PROPFIND XML 解析

final class WebDAVXMLParser: NSObject, XMLParserDelegate {
    private struct RawEntry {
        var href = ""
        var displayName = ""
        var isDirectory = false
        var size: Int64 = 0
        var modified: Date?
        var etag = ""
    }

    private let basePath: String
    private let requestPath: String
    private var rawEntries: [RawEntry] = []
    private var current: RawEntry?
    private var currentText = ""
    private var insideResponse = false

    init(basePath: String, requestPath: String) {
        self.basePath = basePath
        self.requestPath = requestPath
    }

    func parse(_ data: Data) -> [RemoteEntry] {
        rawEntries = []
        current = nil
        currentText = ""
        insideResponse = false
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        let requested = Self.normalize(requestPath)
        return rawEntries.compactMap { raw -> RemoteEntry? in
            let path = Self.relativePath(href: raw.href, basePath: basePath)
            guard !path.isEmpty, Self.normalize(path) != requested else { return nil }
            let name = raw.displayName.isEmpty
                ? (path as NSString).lastPathComponent
                : raw.displayName
            return RemoteEntry(path: path,
                               name: name,
                               isDirectory: raw.isDirectory,
                               size: raw.size,
                               modified: raw.modified,
                               etag: raw.etag)
        }
    }

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let name = Self.localName(elementName)
        currentText = ""
        if name == "response" {
            current = RawEntry()
            insideResponse = true
        } else if name == "collection", insideResponse {
            current?.isDirectory = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = Self.localName(elementName)
        if insideResponse, var entry = current {
            switch name {
            case "href":
                entry.href = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            case "displayname":
                entry.displayName = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            case "getcontentlength":
                entry.size = Int64(currentText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            case "getlastmodified":
                entry.modified = Self.parseDate(currentText.trimmingCharacters(in: .whitespacesAndNewlines))
            case "getetag":
                entry.etag = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            case "response":
                rawEntries.append(entry)
                current = nil
                insideResponse = false
                currentText = ""
                return
            default:
                break
            }
            current = entry
        }
        currentText = ""
    }

    // MARK: 路径处理

    private static func localName(_ elementName: String) -> String {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        return name.lowercased()
    }

    private static func normalize(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func relativePath(href: String, basePath: String) -> String {
        var path = href
        if let url = URL(string: href), url.scheme != nil {
            path = url.path
        }
        if let decoded = path.removingPercentEncoding {
            path = decoded
        }
        var base = basePath
        if let decoded = base.removingPercentEncoding {
            base = decoded
        }
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !base.isEmpty {
            if normalized == base {
                return ""
            }
            if normalized.hasPrefix(base + "/") {
                normalized.removeFirst(base.count)
                normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
        }
        return normalized
    }

    // MARK: 日期

    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func parseDate(_ text: String) -> Date? {
        if let date = httpDateFormatter.date(from: text) { return date }
        if let date = isoFormatter.date(from: text) { return date }
        return nil
    }
}
