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
            servers = decoded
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
        if let data = try? JSONEncoder().encode(servers) {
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
        NSFileProviderManager.getDomains { domains, _ in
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

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(transfers)
                .environmentObject(backup)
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

// MARK: - 文件浏览

struct BrowserView: View {
    @EnvironmentObject private var store: ServerStore
    @EnvironmentObject private var transfers: TransferManager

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
                                showImporter = true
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
                ForEach(entries) { entry in
                    row(for: entry)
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
                Image(systemName: entry.isDirectory ? "folder.fill" : iconName(for: entry.name))
                    .font(.system(size: 22))
                    .foregroundColor(entry.isDirectory ? .blue : .secondary)
                    .frame(width: 30)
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
        Task { await load() }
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
            guard let server = store.current else { return }
            for url in urls {
                let name = url.lastPathComponent
                let target = path.isEmpty ? name : path + "/" + name
                transfers.enqueueUpload(fileURL: url, remotePath: target, server: server)
            }
            show(message: "已加入上传队列")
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
