import SwiftUI
import Combine
import UIKit
import Photos
import FileProvider
import UniformTypeIdentifiers

// MARK: - 服务器模型

struct Server: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var baseURL: String
    var username: String
    var password: String
    var remoteFolder: String

    init(id: UUID = UUID(),
         name: String = "",
         baseURL: String = "",
         username: String = "",
         password: String = "",
         remoteFolder: String = "iPhoneDrive") {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.username = username
        self.password = password
        self.remoteFolder = remoteFolder
    }
}

@MainActor
final class ServerStore: ObservableObject {
    @Published var servers: [Server] = []
    @Published var selectedServerID: UUID?

    private let serversKey = "iphoneDrive.servers.v1"
    private let selectedKey = "iphoneDrive.selected.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: serversKey),
           let decoded = try? JSONDecoder().decode([Server].self, from: data) {
            servers = decoded.map { server in
                var copy = server
                copy.password = Keychain.load(passwordFor: server.id.uuidString) ?? ""
                return copy
            }
        }
        if let raw = UserDefaults.standard.string(forKey: selectedKey),
           let id = UUID(uuidString: raw) {
            selectedServerID = id
        }
        if selectedServerID == nil {
            selectedServerID = servers.first?.id
        }
    }

    var current: Server? {
        if let id = selectedServerID,
           let found = servers.first(where: { $0.id == id }) {
            return found
        }
        return servers.first
    }

    func save() {
        for server in servers {
            Keychain.save(password: server.password, for: server.id.uuidString)
        }
        let sanitized = servers.map { server -> Server in
            var copy = server
            copy.password = ""
            return copy
        }
        if let data = try? JSONEncoder().encode(sanitized) {
            UserDefaults.standard.set(data, forKey: serversKey)
        }
        UserDefaults.standard.set(selectedServerID?.uuidString, forKey: selectedKey)
    }

    func upsert(_ server: Server) {
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
        } else {
            servers.append(server)
        }
        if selectedServerID == nil {
            selectedServerID = server.id
        }
        save()
    }

    func delete(_ server: Server) {
        Keychain.delete(passwordFor: server.id.uuidString)
        servers.removeAll { $0.id == server.id }
        if selectedServerID == server.id {
            selectedServerID = servers.first?.id
        }
        save()
    }
}

// MARK: - 文件 App 集成

enum FileProviderRegistrar {
    static func add(server: Server, completion: @escaping (Result<Void, Error>) -> Void) {
        let domainID = ExtensionConfig.makeDomainIdentifier(name: server.name,
                                                            baseURL: server.baseURL,
                                                            username: server.username,
                                                            password: server.password)
        let config = ExtensionConfig(name: server.name,
                                     baseURL: server.baseURL,
                                     username: server.username,
                                     password: server.password)
        SharedStore.saveConfig(config, domainID: domainID)
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: domainID),
                                          displayName: server.name)
        NSFileProviderManager.add(domain) { error in
            DispatchQueue.main.async {
                if let error {
                    completion(.failure(error))
                } else {
                    completion(.success(()))
                }
            }
        }
    }

    static func remove(domainID: String, completion: @escaping (Result<Void, Error>) -> Void) {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: domainID),
                                          displayName: "")
        NSFileProviderManager.remove(domain) { error in
            SharedStore.removeConfig(domainID: domainID)
            DispatchQueue.main.async {
                if let error {
                    completion(.failure(error))
                } else {
                    completion(.success(()))
                }
            }
        }
    }

    static func loadDomains(completion: @escaping ([NSFileProviderDomain]) -> Void) {
        Task {
            let domains = (try? await NSFileProviderManager.domains()) ?? []
            DispatchQueue.main.async {
                completion(domains)
            }
        }
    }
}

// MARK: - App

@main
struct iPhoneDriveApp: App {
    @StateObject private var store = ServerStore()
    @StateObject private var transfers = TransferManager()
    @StateObject private var backup = PhotoBackupManager()
    @StateObject private var bookmarks = BookmarksStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(transfers)
                .environmentObject(backup)
                .environmentObject(bookmarks)
                .tint(Color(red: 0.18, green: 0.36, blue: 0.92))
        }
    }
}

struct RootView: View {
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            BrowserView(goSettings: { selectedTab = 3 })
                .tabItem { Label("文件", systemImage: "folder") }
                .tag(0)

            TransfersView()
                .tabItem { Label("传输", systemImage: "arrow.up.arrow.down") }
                .tag(1)

            PhotoBackupView()
                .tabItem { Label("相册备份", systemImage: "photo.on.rectangle") }
                .tag(2)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(3)
        }
    }
}

// MARK: - 收藏与最近访问

@MainActor
final class BookmarksStore: ObservableObject {
    @Published var favorites: [String] = []
    @Published var recents: [String] = []

    private let favKey = "iphoneDrive.favorites.v1"
    private let recentKey = "iphoneDrive.recents.v1"
    private let recentLimit = 20

    init() {
        favorites = UserDefaults.standard.stringArray(forKey: favKey) ?? []
        recents = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
    }

    func isFavorite(_ path: String) -> Bool { favorites.contains(path) }

    func toggleFavorite(_ path: String) {
        guard !path.isEmpty else { return }
        if let idx = favorites.firstIndex(of: path) {
            favorites.remove(at: idx)
        } else {
            favorites.append(path)
        }
        UserDefaults.standard.set(favorites, forKey: favKey)
    }

    func addRecent(_ path: String) {
        guard !path.isEmpty else { return }
        recents.removeAll { $0 == path }
        recents.insert(path, at: 0)
        if recents.count > recentLimit { recents.removeLast(recents.count - recentLimit) }
        UserDefaults.standard.set(recents, forKey: recentKey)
    }

    func removeRecent(_ path: String) {
        recents.removeAll { $0 == path }
        UserDefaults.standard.set(recents, forKey: recentKey)
    }
}

// MARK: - 缩略图

final class ThumbnailLoader {
    static let shared = ThumbnailLoader()
    private let cache = NSCache<NSString, UIImage>()

    func cacheKey(_ entry: RemoteEntry) -> String {
        entry.path + "|" + entry.etag + "|" + String(entry.size)
    }

    func cached(_ key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func shouldLoad(_ name: String, size: Int64) -> Bool {
        guard size > 0, size < 12 * 1024 * 1024 else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "heic", "gif", "webp", "bmp"].contains(ext)
    }

    func load(client: WebDAVClient, entry: RemoteEntry, completion: @escaping (UIImage?) -> Void) {
        let key = cacheKey(entry)
        if let image = cache.object(forKey: key as NSString) {
            completion(image)
            return
        }
        guard shouldLoad(entry.name, size: entry.size) else {
            completion(nil)
            return
        }
        Task {
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + entry.name)
            do {
                try await client.download(path: entry.path, to: temp)
                let data = try Data(contentsOf: temp)
                try? FileManager.default.removeItem(at: temp)
                let image = UIImage(data: data)
                if let image {
                    cache.setObject(image, forKey: key as NSString)
                }
                await MainActor.run { completion(image) }
            } catch {
                await MainActor.run { completion(nil) }
            }
        }
    }
}

struct FileThumbnail: View {
    let client: WebDAVClient
    let entry: RemoteEntry
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: fallbackIcon)
                    .font(.system(size: 20))
                    .foregroundColor(.secondary)
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: entry.path) {
            let key = ThumbnailLoader.shared.cacheKey(entry)
            if let cached = ThumbnailLoader.shared.cached(key) {
                image = cached
                return
            }
            ThumbnailLoader.shared.load(client: client, entry: entry) { loaded in
                if let loaded { image = loaded }
            }
        }
    }

    private var fallbackIcon: String {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        if ["mp4", "mov", "mkv", "avi", "m4v"].contains(ext) { return "video" }
        return "photo"
    }
}

// MARK: - 文件浏览

struct BrowserView: View {
    @EnvironmentObject private var store: ServerStore
    @EnvironmentObject private var transfers: TransferManager
    @EnvironmentObject private var bookmarks: BookmarksStore

    let goSettings: () -> Void

    @State private var path = ""
    @State private var entries: [RemoteEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showImporter = false
    @State private var textInputMode: TextInputMode?
    @State private var deleteTarget: RemoteEntry?
    @State private var showDeleteConfirm = false
    @State private var message = ""
    @State private var showMessage = false
    @State private var hasLoaded = false

    private enum TextInputMode: Identifiable {
        case newFolder
        case rename(RemoteEntry)

        var id: String {
            switch self {
            case .newFolder:
                return "new-folder"
            case .rename(let entry):
                return "rename-" + entry.path
            }
        }
    }

    private var components: [String] {
        path.split(separator: "/").map(String.init)
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.current == nil {
                    noServerView
                } else if let errorMessage, entries.isEmpty, !isLoading {
                    errorView(errorMessage)
                } else {
                    contentView
                }
            }
            .navigationTitle(store.current?.name ?? "文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if store.current != nil {
                    ToolbarItem(placement: .navigationBarLeading) {
                        serverMenu
                    }
                    ToolbarItemGroup(placement: .navigationBarTrailing) {
                        Button {
                            Task { await load() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        Menu {
                            Button {
                                textInputMode = .newFolder
                            } label: {
                                Label("新建文件夹", systemImage: "folder.badge.plus")
                            }
                            Button {
                                // 从 Menu 直接弹 fileImporter 在 iOS 上常被菜单关闭动作吞掉，延迟一拍再弹
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                    showImporter = true
                                }
                            } label: {
                                Label("上传文件", systemImage: "square.and.arrow.up")
                            }
                        } label: {
                            Image(systemName: "plus.circle")
                        }
                    }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                handleImport(result)
            }
            .sheet(item: $textInputMode) { mode in
                switch mode {
                case .newFolder:
                    TextInputSheet(title: "新建文件夹",
                                   placeholder: "文件夹名称",
                                   initialText: "") { name in
                        Task { await createFolder(named: name) }
                    }
                case .rename(let entry):
                    TextInputSheet(title: "重命名",
                                   placeholder: "新名称",
                                   initialText: entry.name) { name in
                        Task { await rename(entry, to: name) }
                    }
                }
            }
            .confirmationDialog("确定删除「\(deleteTarget?.name ?? "")」？",
                                isPresented: $showDeleteConfirm,
                                titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let target = deleteTarget {
                        Task { await deleteEntry(target) }
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .alert("提示", isPresented: $showMessage) {
                Button("好") {}
            } message: {
                Text(message)
            }
            .task {
                if !hasLoaded {
                    hasLoaded = true
                    await load()
                }
            }
            .onChange(of: store.selectedServerID) { _ in
                path = ""
                Task { await load() }
            }
        }
    }

    // MARK: 子视图

    private var contentView: some View {
        VStack(spacing: 0) {
            breadcrumb
            List {
                if path.isEmpty && (!bookmarks.favorites.isEmpty || !bookmarks.recents.isEmpty) {
                    if !bookmarks.favorites.isEmpty {
                        Section("收藏") {
                            ForEach(bookmarks.favorites, id: \.self) { fav in
                                shortcutRow(fav, systemImage: "star.fill", tint: .yellow)
                            }
                        }
                    }
                    if !bookmarks.recents.isEmpty {
                        Section("最近访问") {
                            ForEach(bookmarks.recents, id: \.self) { recent in
                                shortcutRow(recent, systemImage: "clock", tint: .secondary)
                            }
                        }
                    }
                }
                Section {
                    ForEach(entries) { entry in
                        row(for: entry)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await load() }
            .overlay {
                if isLoading && entries.isEmpty {
                    ProgressView("加载中…")
                } else if !isLoading && entries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "folder")
                            .font(.system(size: 44))
                            .foregroundColor(.secondary)
                        Text("这个文件夹是空的").foregroundColor(.secondary)
                        Text("点右上角 + 上传文件").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private var breadcrumb: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    navigate(to: "")
                } label: {
                    Label("根目录", systemImage: "externaldrive")
                }
                ForEach(components.indices, id: \.self) { index in
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Button(components[index]) {
                        navigate(to: components[0...index].joined(separator: "/"))
                    }
                }
            }
            .font(.caption)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private var serverMenu: some View {
        Menu {
            ForEach(store.servers) { server in
                Button {
                    store.selectedServerID = server.id
                    store.save()
                    path = ""
                    Task { await load() }
                } label: {
                    if server.id == store.current?.id {
                        Label(server.name, systemImage: "checkmark")
                    } else {
                        Text(server.name)
                    }
                }
            }
            Divider()
            Button {
                goSettings()
            } label: {
                Label("管理服务器", systemImage: "gearshape")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "server.rack")
                Text(store.current?.name ?? "服务器").lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.subheadline)
        }
    }

    private var noServerView: some View {
        VStack(spacing: 16) {
            Image(systemName: "externaldrive.badge.plus")
                .font(.system(size: 56))
                .foregroundColor(.blue)
            Text("先添加一个服务器")
                .font(.title3.bold())
            Text("在设置里填写电脑的 WebDAV 地址、账号和密码")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button("去设置") {
                goSettings()
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func errorView(_ text: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 48))
                .foregroundColor(.orange)
            Text("连接失败").font(.headline)
            Text(text)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试") {
                Task { await load() }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func row(for entry: RemoteEntry) -> some View {
        Button {
            if entry.isDirectory {
                navigate(to: entry.path)
            } else {
                download(entry)
            }
        } label: {
            HStack(spacing: 12) {
                if !entry.isDirectory, let client = makeClient(),
                   ThumbnailLoader.shared.shouldLoad(entry.name, size: entry.size) {
                    FileThumbnail(client: client, entry: entry)
                } else {
                    Image(systemName: entry.isDirectory ? "folder.fill" : iconName(for: entry.name))
                        .font(.system(size: 22))
                        .foregroundColor(entry.isDirectory ? .blue : .secondary)
                        .frame(width: 30)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        if !entry.isDirectory {
                            Text(entry.size.fileSizeText)
                        }
                        if let modified = entry.modified {
                            Text(formatDate(modified))
                        }
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
                Spacer()
                if entry.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deleteTarget = entry
                showDeleteConfirm = true
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                textInputMode = .rename(entry)
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.orange)
            if entry.isDirectory {
                Button {
                    bookmarks.toggleFavorite(entry.path)
                } label: {
                    Label(bookmarks.isFavorite(entry.path) ? "取消收藏" : "收藏",
                          systemImage: bookmarks.isFavorite(entry.path) ? "star.slash" : "star")
                }
                .tint(.yellow)
            }
        }
        .swipeActions(edge: .leading) {
            if !entry.isDirectory {
                Button {
                    download(entry)
                } label: {
                    Label("下载", systemImage: "arrow.down.circle")
                }
                .tint(.green)
            }
        }
    }

    // MARK: 操作

    private func makeClient() -> WebDAVClient? {
        guard let server = store.current else { return nil }
        return WebDAVClient(baseURLString: server.baseURL,
                            username: server.username,
                            password: server.password)
    }

    @MainActor
    private func load() async {
        guard let client = makeClient() else { return }
        isLoading = true
        errorMessage = nil
        do {
            entries = try await client.list(path)
        } catch {
            entries = []
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func navigate(to newPath: String) {
        path = newPath
        if !newPath.isEmpty { bookmarks.addRecent(newPath) }
        Task { await load() }
    }

    private func shortcutRow(_ storedPath: String, systemImage: String, tint: Color) -> some View {
        Button {
            navigate(to: storedPath)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage).foregroundColor(tint)
                Text((storedPath as NSString).lastPathComponent).foregroundColor(.primary)
                Spacer()
                Text(storedPath).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }

    private func createFolder(named name: String) async {
        guard let client = makeClient() else { return }
        let target = path.isEmpty ? name : path + "/" + name
        do {
            try await client.createFolder(target)
            await load()
        } catch {
            show(message: error.localizedDescription)
        }
    }

    private func rename(_ entry: RemoteEntry, to name: String) async {
        guard let client = makeClient() else { return }
        let parent = (entry.path as NSString).deletingLastPathComponent
        let target = parent.isEmpty ? name : parent + "/" + name
        do {
            try await client.move(from: entry.path, to: target)
            await load()
        } catch {
            show(message: error.localizedDescription)
        }
    }

    private func deleteEntry(_ entry: RemoteEntry) async {
        guard let client = makeClient() else { return }
        do {
            try await client.delete(path: entry.path)
            await load()
        } catch {
            show(message: error.localizedDescription)
        }
    }

    private func download(_ entry: RemoteEntry) {
        guard let server = store.current else { return }
        transfers.enqueueDownload(entry: entry, server: server)
        show(message: "已加入下载，去「传输」查看进度")
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let server = store.current else {
                show(message: "请先在设置里添加服务器")
                return
            }
            if urls.isEmpty { return }
            var queued = 0
            var failed = 0
            for url in urls {
                // 选中后立刻在安全作用域内拷到沙盒，避免异步任务里作用域失效导致“无反应”
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                do {
                    let folder = FileManager.default.temporaryDirectory
                        .appendingPathComponent("Incoming", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let local = folder.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
                    if FileManager.default.fileExists(atPath: local.path) {
                        try FileManager.default.removeItem(at: local)
                    }
                    try FileManager.default.copyItem(at: url, to: local)
                    let name = url.lastPathComponent
                    let target = path.isEmpty ? name : path + "/" + name
                    transfers.enqueueUpload(fileURL: local, remotePath: target, server: server)
                    queued += 1
                } catch {
                    failed += 1
                }
            }
            if queued > 0 {
                show(message: "已加入上传队列 \(queued) 个" + (failed > 0 ? "，失败 \(failed) 个" : ""))
            } else {
                show(message: "上传失败：无法读取所选文件（可在「文件」App 里先把文件下载到本机再试）")
            }
        case .failure(let error):
            show(message: error.localizedDescription)
        }
    }

    private func show(message text: String) {
        message = text
        showMessage = true
    }

    private func iconName(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "gif", "webp", "bmp":
            return "photo"
        case "mp4", "mov", "mkv", "avi", "m4v":
            return "video"
        case "mp3", "wav", "m4a", "flac", "aac":
            return "music.note"
        case "pdf":
            return "doc.richtext"
        case "zip", "rar", "7z", "tar", "gz":
            return "archivebox"
        case "txt", "md", "json", "xml", "swift", "py", "js", "html", "css":
            return "doc.text"
        default:
            return "doc"
        }
    }
}

// MARK: - 文本输入弹窗

struct TextInputSheet: View {
    let title: String
    let placeholder: String
    let onDone: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(title: String, placeholder: String, initialText: String, onDone: @escaping (String) -> Void) {
        self.title = title
        self.placeholder = placeholder
        self.onDone = onDone
        _text = State(initialValue: initialText)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField(placeholder, text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !value.isEmpty {
                            onDone(value)
                        }
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.height(200)])
    }
}

// MARK: - 传输队列

struct TransferTask: Identifiable {
    enum Direction: Equatable {
        case upload
        case download
    }

    enum Status: Equatable {
        case waiting
        case running
        case done
        case failed
    }

    let id: UUID
    let name: String
    let direction: Direction
    let remotePath: String
    let serverName: String
    var progress: Double
    var status: Status
    var message: String?
    var savedURL: URL?

    init(id: UUID = UUID(),
         name: String,
         direction: Direction,
         remotePath: String,
         serverName: String,
         progress: Double = 0,
         status: Status = .waiting,
         message: String? = nil,
         savedURL: URL? = nil) {
        self.id = id
        self.name = name
        self.direction = direction
        self.remotePath = remotePath
        self.serverName = serverName
        self.progress = progress
        self.status = status
        self.message = message
        self.savedURL = savedURL
    }
}

@MainActor
final class TransferManager: ObservableObject {
    @Published var tasks: [TransferTask] = []

    private enum Payload {
        case upload(fileURL: URL, remotePath: String, server: Server)
        case download(entry: RemoteEntry, server: Server)
    }

    private var pendingJobs: [(UUID, Payload)] = []
    private var runningCount = 0
    private let maxConcurrent = 2
    private let maxRetry = 3

    func enqueueUpload(fileURL: URL, remotePath: String, server: Server) {
        let task = TransferTask(name: fileURL.lastPathComponent,
                                direction: .upload,
                                remotePath: remotePath,
                                serverName: server.name)
        tasks.insert(task, at: 0)
        pendingJobs.append((task.id, .upload(fileURL: fileURL, remotePath: remotePath, server: server)))
        pump()
    }

    func enqueueDownload(entry: RemoteEntry, server: Server) {
        let task = TransferTask(name: entry.name,
                                direction: .download,
                                remotePath: entry.path,
                                serverName: server.name)
        tasks.insert(task, at: 0)
        pendingJobs.append((task.id, .download(entry: entry, server: server)))
        pump()
    }

    func clearFinished() {
        tasks.removeAll { $0.status == .done || $0.status == .failed }
    }

    private func pump() {
        while runningCount < maxConcurrent && !pendingJobs.isEmpty {
            let (id, payload) = pendingJobs.removeFirst()
            runningCount += 1
            Task {
                let bg = UIApplication.shared.beginBackgroundTask(withName: "Transfer")
                switch payload {
                case .upload(let fileURL, let remotePath, let server):
                    await self.runUpload(id: id, fileURL: fileURL, remotePath: remotePath, server: server)
                case .download(let entry, let server):
                    await self.runDownload(id: id, entry: entry, server: server)
                }
                if bg != .invalid {
                    UIApplication.shared.endBackgroundTask(bg)
                }
                self.runningCount -= 1
                self.pump()
            }
        }
    }

    private func runUpload(id: UUID, fileURL: URL, remotePath: String, server: Server) async {
        update(id) { $0.status = .running }
        var temporaryURL: URL?
        for attempt in 1...maxRetry {
            do {
                let local = try temporaryURL ?? copyToTemporary(fileURL)
                temporaryURL = local
                guard let client = makeClient(server) else { throw WebDAVError.invalidURL }
                try await client.upload(fileURL: local, to: remotePath) { [weak self] value in
                    Task { @MainActor in
                        self?.update(id) { $0.progress = value }
                    }
                }
                if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
                update(id) {
                    $0.status = .done
                    $0.progress = 1
                }
                return
            } catch {
                if attempt < maxRetry {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 600_000_000)
                    continue
                }
                if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
                update(id) {
                    $0.status = .failed
                    $0.message = "重试 \(maxRetry) 次仍失败：" + error.localizedDescription
                }
                return
            }
        }
    }

    private func runDownload(id: UUID, entry: RemoteEntry, server: Server) async {
        update(id) { $0.status = .running }
        var destination: URL?
        for attempt in 1...maxRetry {
            do {
                guard let client = makeClient(server) else { throw WebDAVError.invalidURL }
                let target: URL
                if let destination {
                    target = destination
                } else {
                    target = try downloadDestination(name: entry.name)
                    destination = target
                }
                try await client.download(path: entry.path, to: target) { [weak self] value in
                    Task { @MainActor in
                        self?.update(id) { $0.progress = value }
                    }
                }
                update(id) {
                    $0.status = .done
                    $0.progress = 1
                    $0.savedURL = target
                }
                return
            } catch {
                if attempt < maxRetry {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 600_000_000)
                    continue
                }
                update(id) {
                    $0.status = .failed
                    $0.message = "重试 \(maxRetry) 次仍失败：" + error.localizedDescription
                }
                return
            }
        }
    }

    private func makeClient(_ server: Server) -> WebDAVClient? {
        WebDAVClient(baseURLString: server.baseURL,
                     username: server.username,
                     password: server.password)
    }

    private func update(_ id: UUID, _ change: (inout TransferTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[index])
    }

    private func copyToTemporary(_ url: URL) throws -> URL {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: destination)
        return destination
    }

    private func downloadDestination(name: String) throws -> URL {
        let documents = try FileManager.default.url(for: .documentDirectory,
                                                    in: .userDomainMask,
                                                    appropriateFor: nil,
                                                    create: true)
        let folder = documents.appendingPathComponent("下载", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return uniqueDestination(in: folder, name: name)
    }

    private func uniqueDestination(in folder: URL, name: String) -> URL {
        var candidate = folder.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            candidate = folder.appendingPathComponent(nextName)
            index += 1
        }
        return candidate
    }
}

struct TransfersView: View {
    @EnvironmentObject private var transfers: TransferManager

    var body: some View {
        NavigationStack {
            Group {
                if transfers.tasks.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.up.arrow.down.circle")
                            .font(.system(size: 48))
                            .foregroundColor(.secondary)
                        Text("还没有传输任务").foregroundColor(.secondary)
                    }
                } else {
                    List {
                        ForEach(transfers.tasks) { task in
                            TransferRow(task: task)
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("传输")
            .toolbar {
                if !transfers.tasks.isEmpty {
                    Button("清除已完成") {
                        transfers.clearFinished()
                    }
                }
            }
        }
    }
}

struct TransferRow: View {
    let task: TransferTask

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: task.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .foregroundColor(task.direction == .upload ? .blue : .green)
                Text(task.name).lineLimit(1)
                Spacer()
                statusView
            }
            if task.status == .running || task.status == .waiting {
                ProgressView(value: task.progress)
            }
            HStack {
                Text(task.remotePath)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                if task.status == .done, let url = task.savedURL {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderless)
                }
            }
            if let message = task.message, task.status == .failed {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusView: some View {
        switch task.status {
        case .waiting:
            Text("等待").font(.caption).foregroundColor(.secondary)
        case .running:
            Text("\(Int(task.progress * 100))%").font(.caption).foregroundColor(.blue)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundColor(.red)
        }
    }
}

// MARK: - 相册备份

final class PhotoChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    var onChange: (() -> Void)?
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in
            self?.onChange?()
        }
    }
}

@MainActor
final class PhotoBackupManager: ObservableObject {
    @Published var isRunning = false
    @Published var total = 0
    @Published var finished = 0
    @Published var failed = 0
    @Published var currentName = ""
    @Published var lastError: String?
    @Published var autoEnabled = false

    private var worker: Task<Void, Never>?
    private let uploadedKey = "iphoneDrive.uploadedAssets.v1"
    private let observer = PhotoChangeObserver()
    private var autoRegistered = false
    private var autoServer: Server?
    private var autoFolder = "iPhoneDrive"

    func start(server: Server, folder: String) {
        guard !isRunning else { return }
        isRunning = true
        total = 0
        finished = 0
        failed = 0
        currentName = ""
        lastError = nil
        worker = Task { [weak self] in
            guard let self else { return }
            await self.run(server: server, folder: folder)
        }
    }

    func stop() {
        worker?.cancel()
        worker = nil
        isRunning = false
    }

    /// 开关自动备份（应用在前台时监听相册变化，新增照片自动上传）。
    func updateAuto(enabled: Bool, server: Server?, folder: String) {
        autoEnabled = enabled
        if let server { autoServer = server }
        autoFolder = folder
        if enabled {
            if !autoRegistered {
                observer.onChange = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.autoEnabled, !self.isRunning, let server = self.autoServer else { return }
                        self.start(server: server, folder: self.autoFolder)
                    }
                }
                PHPhotoLibrary.shared().register(observer)
                autoRegistered = true
            }
        } else {
            if autoRegistered {
                PHPhotoLibrary.shared().unregisterChangeObserver(observer)
                autoRegistered = false
            }
        }
    }

    private func run(server: Server, folder: String) async {
        defer { isRunning = false }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            lastError = "没有相册访问权限，请到 设置 > 隐私 > 照片 中开启"
            return
        }
        guard let client = WebDAVClient(baseURLString: server.baseURL,
                                        username: server.username,
                                        password: server.password) else {
            lastError = "服务器地址无效"
            return
        }
        let remoteFolder = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        do {
            try await client.createFolderIfNeeded(remoteFolder)
        } catch {
            lastError = "创建远程文件夹失败：" + error.localizedDescription
            return
        }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let result = PHAsset.fetchAssets(with: options)
        var assets: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in
            assets.append(asset)
        }
        total = assets.count
        var uploaded = Set(UserDefaults.standard.stringArray(forKey: uploadedKey) ?? [])
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "PhotoBackup")
        defer {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
            }
        }
        for asset in assets {
            if Task.isCancelled { break }
            let identifier = asset.localIdentifier
            if uploaded.contains(identifier) {
                finished += 1
                continue
            }
            currentName = asset.creationDate.map { Self.dateFormatter.string(from: $0) } ?? "照片"
            do {
                let exported = try await Self.export(asset)
                defer { try? FileManager.default.removeItem(at: exported.url) }
                let remotePath = remoteFolder.isEmpty ? exported.name : remoteFolder + "/" + exported.name
                try await client.upload(fileURL: exported.url, to: remotePath)
                uploaded.insert(identifier)
                UserDefaults.standard.set(Array(uploaded), forKey: uploadedKey)
                finished += 1
            } catch {
                failed += 1
                lastError = error.localizedDescription
            }
        }
        currentName = ""
    }

    private static func export(_ asset: PHAsset) async throws -> (url: URL, name: String) {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first else {
            throw NSError(domain: "iPhoneDrive", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法读取照片资源"])
        }
        let stamp = dateFormatter.string(from: asset.creationDate ?? Date())
        let name = stamp + "_" + resource.originalFilename
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "-" + name)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: destination, options: nil) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        return (destination, name)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter
    }()
}

struct PhotoBackupView: View {
    @EnvironmentObject private var store: ServerStore
    @EnvironmentObject private var backup: PhotoBackupManager
    @AppStorage("photoBackupFolder") private var folder = "iPhoneDrive"
    @AppStorage("photoAutoBackup") private var autoBackup = false

    var body: some View {
        NavigationStack {
            Form {
                Section("目标") {
                    HStack {
                        Text("服务器")
                        Spacer()
                        Text(store.current?.name ?? "未选择")
                            .foregroundColor(.secondary)
                    }
                    TextField("远程文件夹", text: $folder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    Toggle("自动备份新照片", isOn: $autoBackup)
                        .onChange(of: autoBackup) { newValue in
                            backup.updateAuto(enabled: newValue, server: store.current, folder: folder)
                        }
                } footer: {
                    Text("开启后，当 App 在前台且相册有新照片时自动上传（受系统限制，App 完全关闭时不会自动传）。")
                }
                Section("进度") {
                    if backup.isRunning || backup.total > 0 {
                        ProgressView(value: Double(backup.finished),
                                     total: Double(max(backup.total, 1)))
                        HStack {
                            Text("已备份 \(backup.finished)/\(backup.total)")
                            Spacer()
                            if backup.failed > 0 {
                                Text("失败 \(backup.failed)").foregroundColor(.red)
                            }
                        }
                        .font(.caption)
                        if !backup.currentName.isEmpty {
                            Text(backup.currentName)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text("待机").foregroundColor(.secondary)
                    }
                    if let error = backup.lastError {
                        Text(error).font(.caption).foregroundColor(.red)
                    }
                }
                Section {
                    Button {
                        if backup.isRunning {
                            backup.stop()
                        } else if let server = store.current {
                            backup.start(server: server, folder: folder)
                        }
                    } label: {
                        Text(backup.isRunning ? "停止备份" : "立即备份相册")
                            .frame(maxWidth: .infinity)
                            .foregroundColor(backup.isRunning ? .red : .blue)
                    }
                    .disabled(store.current == nil)
                } footer: {
                    Text("会跳过已经备份过的照片和视频。建议插上电源并保持 App 在前台。")
                }
            }
            .navigationTitle("相册备份")
            .onAppear {
                if autoBackup {
                    backup.updateAuto(enabled: true, server: store.current, folder: folder)
                }
            }
        }
    }
}

// MARK: - 设置

struct SettingsView: View {
    @EnvironmentObject private var store: ServerStore

    @State private var showEditor = false
    @State private var editingServer: Server?
    @State private var message = ""
    @State private var showMessage = false
    @State private var domains: [NSFileProviderDomain] = []
    @State private var working = false

    var body: some View {
        NavigationStack {
            List {
                Section("服务器") {
                    ForEach(store.servers) { server in
                        Button {
                            editingServer = server
                            showEditor = true
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(server.name).foregroundColor(.primary)
                                    Text(server.baseURL).font(.caption).foregroundColor(.secondary)
                                }
                                Spacer()
                                if server.id == store.current?.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.blue)
                                }
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                store.delete(server)
                                refreshDomains()
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                    Button {
                        editingServer = nil
                        showEditor = true
                    } label: {
                        Label("添加服务器", systemImage: "plus.circle")
                    }
                }

                Section("文件 App 集成") {
                    if let server = store.current {
                        Button {
                            addCurrentToFiles(server)
                        } label: {
                            Label("把「\(server.name)」添加到文件 App", systemImage: "folder.badge.plus")
                        }
                        .disabled(working)
                    }
                    ForEach(domains, id: \.identifier.rawValue) { domain in
                        HStack {
                            Image(systemName: "folder")
                            Text(domain.displayName)
                            Spacer()
                            Button("移除") {
                                removeDomain(domain)
                            }
                            .foregroundColor(.red)
                        }
                    }
                    Text("添加后打开「文件」App → 浏览 → 右上角 ••• → 编辑 → 打开对应的位置。若签名工具没有签 .appex，可能添加失败。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("Windows 电脑端") {
                    Text("1. 安装 rclone（单文件 exe）\n2. 运行：\nrclone serve webdav \"X:\\Files\" --addr :8080 --user iphone --pass 你的密码\n3. 手机地址填 http://电脑IP:8080")
                        .font(.caption)
                        .textSelection(.enabled)
                }

                Section("关于") {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text("1.0").foregroundColor(.secondary)
                    }
                    Text("iPhoneDrive · WebDAV 文件管理 + 相册备份")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .sheet(isPresented: $showEditor) {
                ServerEditorView(server: editingServer) { saved in
                    store.upsert(saved)
                    store.save()
                    refreshDomains()
                }
            }
            .alert("提示", isPresented: $showMessage) {
                Button("好") {}
            } message: {
                Text(message)
            }
            .onAppear {
                refreshDomains()
            }
        }
    }

    private func addCurrentToFiles(_ server: Server) {
        working = true
        FileProviderRegistrar.add(server: server) { result in
            working = false
            switch result {
            case .success:
                message = "已添加，请到「文件」App 里打开"
            case .failure(let error):
                message = "添加失败：" + error.localizedDescription
            }
            showMessage = true
            refreshDomains()
        }
    }

    private func removeDomain(_ domain: NSFileProviderDomain) {
        FileProviderRegistrar.remove(domainID: domain.identifier.rawValue) { result in
            if case .failure(let error) = result {
                message = "移除失败：" + error.localizedDescription
                showMessage = true
            }
            refreshDomains()
        }
    }

    private func refreshDomains() {
        FileProviderRegistrar.loadDomains { list in
            domains = list
        }
    }
}

struct ServerEditorView: View {
    @Environment(\.dismiss) private var dismiss

    let original: Server?
    let onSave: (Server) -> Void

    @State private var name: String
    @State private var baseURL: String
    @State private var username: String
    @State private var password: String
    @State private var remoteFolder: String
    @State private var testing = false
    @State private var testResult: String?

    init(server: Server?, onSave: @escaping (Server) -> Void) {
        self.original = server
        self.onSave = onSave
        _name = State(initialValue: server?.name ?? "")
        _baseURL = State(initialValue: server?.baseURL ?? "http://")
        _username = State(initialValue: server?.username ?? "")
        _password = State(initialValue: server?.password ?? "")
        _remoteFolder = State(initialValue: server?.remoteFolder ?? "iPhoneDrive")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("名称") {
                    TextField("例如：我的电脑", text: $name)
                }
                Section("连接") {
                    TextField("http://192.168.137.1:8080", text: $baseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码", text: $password)
                }
                Section {
                    Button {
                        testConnection()
                    } label: {
                        HStack {
                            Text("测试连接")
                            if testing {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(testing || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let testResult {
                        Text(testResult)
                            .font(.caption)
                            .foregroundColor(testResult.hasPrefix("连接成功") ? .green : .red)
                    }
                }
                Section("相册备份") {
                    TextField("远程文件夹", text: $remoteFolder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle(original == nil ? "添加服务器" : "编辑服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func testConnection() {
        guard let client = WebDAVClient(baseURLString: baseURL,
                                        username: username,
                                        password: password) else {
            testResult = "地址格式不对"
            return
        }
        testing = true
        testResult = nil
        Task {
            do {
                let count = try await client.testConnection()
                testResult = "连接成功，根目录 \(count) 项"
            } catch {
                testResult = "连接失败：" + error.localizedDescription
            }
            testing = false
        }
    }

    private func save() {
        var server = original ?? Server()
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        server.name = trimmedName.isEmpty ? "我的电脑" : trimmedName
        server.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        server.username = username
        server.password = password
        let trimmedFolder = remoteFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        server.remoteFolder = trimmedFolder.isEmpty ? "iPhoneDrive" : trimmedFolder
        onSave(server)
        dismiss()
    }
}

// MARK: - 小工具

extension Int64 {
    var fileSizeText: String {
        ByteCountFormatter.string(fromByteCount: self, countStyle: .file)
    }
}

private let displayDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter
}()

func formatDate(_ date: Date) -> String {
    displayDateFormatter.string(from: date)
}
