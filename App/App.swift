import SwiftUI
import Combine
import UIKit
import Photos
import PhotosUI
import FileProvider
import UniformTypeIdentifiers
import BackgroundTasks
import Security

// MARK: - 数据模型

struct ServerProfile: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var lanURL: String        // 例如 http://192.168.137.1:8080
    var publicURL: String     // 例如 http://myiphone.dynv6.net:8080 或 http://[2409:...]:8080
    var username: String
    var password: String      // 内存里用，实际持久化到 Keychain
    var publicFolder: String
    var allowCellularUpload: Bool

    init(id: UUID = UUID(),
         name: String = "",
         lanURL: String = "http://192.168.137.1:8080",
         publicURL: String = "",
         username: String = "iphone",
         password: String = "",
         publicFolder: String = "iPhoneDrive",
         allowCellularUpload: Bool = true) {
        self.id = id
        self.name = name
        self.lanURL = lanURL
        self.publicURL = publicURL
        self.username = username
        self.password = password
        self.publicFolder = publicFolder
        self.allowCellularUpload = allowCellularUpload
    }

    var displayURL: String { publicURL.isEmpty ? lanURL : publicURL }
}

// MARK: - 服务器存储

@MainActor
final class ServerStore: ObservableObject {
    @Published var profiles: [ServerProfile] = []
    @Published var selectedID: UUID?

    private let profilesKey = "iphoneDrive.profiles.v2"
    private let selectedKey = "iphoneDrive.selected.v2"

    init() {
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let decoded = try? JSONDecoder().decode([ServerProfile].self, from: data) {
            profiles = decoded.map { profile in
                var copy = profile
                copy.password = Keychain.load(passwordFor: profile.id.uuidString) ?? ""
                return copy
            }
        }
        if let raw = UserDefaults.standard.string(forKey: selectedKey), let id = UUID(uuidString: raw) {
            selectedID = id
        }
        if selectedID == nil { selectedID = profiles.first?.id }
    }

    var current: ServerProfile? {
        if let id = selectedID, let found = profiles.first(where: { $0.id == id }) { return found }
        return profiles.first
    }

    func save() {
        for profile in profiles {
            Keychain.save(password: profile.password, for: profile.id.uuidString)
        }
        let sanitized = profiles.map { profile -> ServerProfile in
            var copy = profile
            copy.password = ""
            return copy
        }
        if let data = try? JSONEncoder().encode(sanitized) {
            UserDefaults.standard.set(data, forKey: profilesKey)
        }
        UserDefaults.standard.set(selectedID?.uuidString, forKey: selectedKey)
    }

    func upsert(_ profile: ServerProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        if selectedID == nil { selectedID = profile.id }
        save()
    }

    func delete(_ profile: ServerProfile) {
        Keychain.delete(passwordFor: profile.id.uuidString)
        profiles.removeAll { $0.id == profile.id }
        if selectedID == profile.id { selectedID = profiles.first?.id }
        save()
    }
}

// MARK: - 端点解析辅助

func makeResolvedClient(for profile: ServerProfile) async -> (client: WebDAVClient, endpoint: ResolvedEndpoint)? {
    guard let endpoint = await EndpointResolver.shared.resolve(profile) else { return nil }
    guard let client = WebDAVClient(baseURLString: endpoint.url.absoluteString,
                                    username: profile.username,
                                    password: profile.password) else { return nil }
    return (client, endpoint)
}

// MARK: - 文件 App 集成

enum FileProviderRegistrar {
    static func add(profile: ServerProfile, completion: @escaping (Result<Void, Error>) -> Void) {
        let domainID = ExtensionConfig.makeDomainIdentifier(name: profile.name,
                                                            lanURL: profile.lanURL,
                                                            publicURL: profile.publicURL,
                                                            username: profile.username,
                                                            password: profile.password)
        let config = ExtensionConfig(name: profile.name,
                                     lanURL: profile.lanURL,
                                     publicURL: profile.publicURL,
                                     username: profile.username,
                                     password: profile.password)
        SharedStore.saveConfig(config, domainID: domainID)
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: domainID),
                                          displayName: profile.name)
        NSFileProviderManager.add(domain) { error in
            DispatchQueue.main.async {
                if let error { completion(.failure(error)) } else { completion(.success(())) }
            }
        }
    }

    static func remove(domainID: String, completion: @escaping (Result<Void, Error>) -> Void) {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: domainID),
                                          displayName: "")
        NSFileProviderManager.remove(domain) { error in
            SharedStore.removeConfig(domainID: domainID)
            DispatchQueue.main.async {
                if let error { completion(.failure(error)) } else { completion(.success(())) }
            }
        }
    }

    static func loadDomains(completion: @escaping ([NSFileProviderDomain]) -> Void) {
        Task {
            let domains = (try? await NSFileProviderManager.domains()) ?? []
            DispatchQueue.main.async { completion(domains) }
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
        if let idx = favorites.firstIndex(of: path) { favorites.remove(at: idx) } else { favorites.append(path) }
        UserDefaults.standard.set(favorites, forKey: favKey)
    }

    func addRecent(_ path: String) {
        guard !path.isEmpty else { return }
        recents.removeAll { $0 == path }
        recents.insert(path, at: 0)
        if recents.count > recentLimit { recents.removeLast(recents.count - recentLimit) }
        UserDefaults.standard.set(recents, forKey: recentKey)
    }
}

// MARK: - 缩略图

final class ThumbnailLoader {
    static let shared = ThumbnailLoader()
    private let cache = NSCache<NSString, UIImage>()

    func cacheKey(_ entry: RemoteEntry) -> String { entry.path + "|" + entry.etag + "|" + String(entry.size) }
    func cached(_ key: String) -> UIImage? { cache.object(forKey: key as NSString) }

    func shouldLoad(_ name: String, size: Int64) -> Bool {
        guard size > 0, size < 12 * 1024 * 1024 else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "heic", "gif", "webp", "bmp"].contains(ext)
    }

    func load(client: WebDAVClient, entry: RemoteEntry, completion: @escaping (UIImage?) -> Void) {
        let key = cacheKey(entry)
        if let image = cache.object(forKey: key as NSString) { completion(image); return }
        guard shouldLoad(entry.name, size: entry.size) else { completion(nil); return }
        Task {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + entry.name)
            do {
                try await client.download(path: entry.path, to: temp)
                let data = try Data(contentsOf: temp)
                try? FileManager.default.removeItem(at: temp)
                let image = UIImage(data: data)
                if let image { cache.setObject(image, forKey: key as NSString) }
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
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo").font(.system(size: 20)).foregroundColor(.secondary)
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: entry.path) {
            let key = ThumbnailLoader.shared.cacheKey(entry)
            if let cached = ThumbnailLoader.shared.cached(key) { image = cached; return }
            ThumbnailLoader.shared.load(client: client, entry: entry) { loaded in
                if let loaded { image = loaded }
            }
        }
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundUploader.shared.setBackgroundCompletion(completionHandler)
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 液态玻璃：底部标签栏用半透明模糊背景
        // 整体白色主题：导航栏用浅色模糊背景
        let navAppearance = UINavigationBarAppearance()
        navAppearance.configureWithDefaultBackground()
        navAppearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterialLight)
        UINavigationBar.appearance().standardAppearance = navAppearance
        UINavigationBar.appearance().scrollEdgeAppearance = navAppearance

        PhotoBackupManager.shared.registerBackgroundTask()
        return true
    }
}

@main
struct iPhoneDriveApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = ServerStore()
    @StateObject private var downloads = DownloadManager.shared
    @StateObject private var backup = PhotoBackupManager.shared
    @StateObject private var bookmarks = BookmarksStore()
    @StateObject private var uploader = BackgroundUploader.shared
    @StateObject private var network = NetworkMonitor.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(downloads)
                .environmentObject(backup)
                .environmentObject(bookmarks)
                .environmentObject(uploader)
                .environmentObject(network)
                .tint(Color(red: 0.18, green: 0.36, blue: 0.92))
                .preferredColorScheme(.light)
        }
    }
}

struct RootView: View {
    @State private var selectedTab = 0

    private let tabs: [GlassTabBar.Tab] = [
        .init(title: "文件", icon: "folder.fill"),
        .init(title: "传输", icon: "arrow.up.arrow.down"),
        .init(title: "备份", icon: "photo.on.rectangle"),
        .init(title: "设置", icon: "gearshape.fill")
    ]

    var body: some View {
        TabView(selection: $selectedTab) {
            BrowserView(goSettings: { selectedTab = 3 }).tag(0)
            TransfersView().tag(1)
            PhotoBackupView().tag(2)
            SettingsView().tag(3)
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .background(Color(uiColor: .systemBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            GlassTabBar(tabs: tabs, selection: $selectedTab)
        }
    }
}

// MARK: - 液态玻璃底部标签栏

struct GlassTabBar: View {
    struct Tab {
        let title: String
        let icon: String
    }

    let tabs: [Tab]
    @Binding var selection: Int
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs.indices, id: \.self) { i in
                Button {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) { selection = i }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tabs[i].icon)
                            .font(.system(size: 19, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                        Text(tabs[i].title)
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(selection == i ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background {
                        if selection == i {
                            Capsule(style: .continuous)
                                .fill(Color.white.opacity(0.78))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.9), lineWidth: 1))
                                .shadow(color: Color.black.opacity(0.10), radius: 6, y: 2)
                                .matchedGeometryEffect(id: "selectedPill", in: ns)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .background {
            // 液态玻璃：模糊 + 半透明白 + 顶部高光 + 厚度内阴影 + 柔和外阴影
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    Capsule(style: .continuous).fill(
                        LinearGradient(colors: [Color.white.opacity(0.55), Color.white.opacity(0.16)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(colors: [Color.white.opacity(0.95), Color.white.opacity(0.30)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 1.2
                        )
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color(red: 0.6, green: 0.75, blue: 1.0).opacity(0.22), lineWidth: 6)
                        .blur(radius: 6)
                )
                .shadow(color: Color.black.opacity(0.18), radius: 22, x: 0, y: 10)
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }
}

// MARK: - 文件浏览

struct BrowserView: View {
    @EnvironmentObject private var store: ServerStore
    @EnvironmentObject private var uploader: BackgroundUploader
    @EnvironmentObject private var bookmarks: BookmarksStore

    let goSettings: () -> Void

    @State private var path = ""
    @State private var entries: [RemoteEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showDocPicker = false
    @State private var showPhotoPicker = false
    @State private var textInputMode: TextInputMode?
    @State private var deleteTarget: RemoteEntry?
    @State private var showDeleteConfirm = false
    @State private var showForceDelete = false
    @State private var message = ""
    @State private var showMessage = false
    @State private var hasLoaded = false

    private enum TextInputMode: Identifiable {
        case newFolder
        case rename(RemoteEntry)
        var id: String {
            switch self {
            case .newFolder: return "new-folder"
            case .rename(let entry): return "rename-" + entry.path
            }
        }
    }

    private var components: [String] { path.split(separator: "/").map(String.init) }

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
                    ToolbarItem(placement: .navigationBarLeading) { serverMenu }
                    ToolbarItemGroup(placement: .navigationBarTrailing) {
                        Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        Menu {
                            Button { textInputMode = .newFolder } label: {
                                Label("新建文件夹", systemImage: "folder.badge.plus")
                            }
                            Button {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showDocPicker = true }
                            } label: {
                                Label("上传文件（文件 App）", systemImage: "folder")
                            }
                            Button {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showPhotoPicker = true }
                            } label: {
                                Label("上传照片/视频", systemImage: "photo.on.rectangle")
                            }
                        } label: { Image(systemName: "plus.circle") }
                    }
                }
            }
            .sheet(isPresented: $showDocPicker) {
                DocumentPickerView { urls in
                    showDocPicker = false
                    handlePicked(urls)
                }
            }
            .sheet(isPresented: $showPhotoPicker) {
                PhotoPickerView { urls in
                    showPhotoPicker = false
                    handlePicked(urls)
                }
            }
            .sheet(item: $textInputMode) { mode in
                switch mode {
                case .newFolder:
                    TextInputSheet(title: "新建文件夹", placeholder: "文件夹名称", initialText: "") { name in
                        Task { await createFolder(named: name) }
                    }
                case .rename(let entry):
                    TextInputSheet(title: "重命名", placeholder: "新名称", initialText: entry.name) { name in
                        Task { await rename(entry, to: name) }
                    }
                }
            }
            .confirmationDialog("确定删除「\(deleteTarget?.name ?? "")」？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) { if let t = deleteTarget { Task { await deleteEntry(t) } } }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("强制删除「\(deleteTarget?.name ?? "")」（含子项，不可恢复）？", isPresented: $showForceDelete, titleVisibility: .visible) {
                Button("强制删除", role: .destructive) { if let t = deleteTarget { Task { await deleteEntry(t, recursive: true) } } }
                Button("取消", role: .cancel) {}
            }
            .alert("提示", isPresented: $showMessage) { Button("好") {} } message: { Text(message) }
            .task { if !hasLoaded { hasLoaded = true; await load() } }
            .onChange(of: store.selectedID) { _ in path = ""; Task { await load() } }
        }
    }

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
                    ForEach(entries) { entry in row(for: entry) }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await load() }
            .overlay {
                if isLoading && entries.isEmpty {
                    ProgressView("加载中…")
                } else if !isLoading && entries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "folder").font(.system(size: 44)).foregroundColor(.secondary)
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
                Button { navigate(to: "") } label: { Label("根目录", systemImage: "externaldrive") }
                ForEach(components.indices, id: \.self) { index in
                    Image(systemName: "chevron.right").font(.caption2).foregroundColor(.secondary)
                    Button(components[index]) { navigate(to: components[0...index].joined(separator: "/")) }
                }
            }
            .font(.caption).padding(.horizontal, 16).padding(.vertical, 8)
        }
    }

    private var serverMenu: some View {
        Menu {
            ForEach(store.profiles) { profile in
                Button {
                    store.selectedID = profile.id
                    store.save()
                    path = ""
                    Task { await load() }
                } label: {
                    if profile.id == store.current?.id { Label(profile.name, systemImage: "checkmark") } else { Text(profile.name) }
                }
            }
            Divider()
            Button { goSettings() } label: { Label("管理服务器", systemImage: "gearshape") }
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
            Image(systemName: "externaldrive.badge.plus").font(.system(size: 56)).foregroundColor(.blue)
            Text("先添加一个服务器").font(.title3.bold())
            Text("在设置里填写电脑的 LAN / 公网 WebDAV 地址、账号和密码").font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center).padding(.horizontal, 40)
            Button("去设置") { goSettings() }.buttonStyle(.borderedProminent)
        }
    }

    private func errorView(_ text: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark").font(.system(size: 48)).foregroundColor(.orange)
            Text("连接失败").font(.headline)
            Text(text).font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center).padding(.horizontal, 32)
            Button("重试") { Task { await load() } }.buttonStyle(.borderedProminent)
        }
    }

    private func row(for entry: RemoteEntry) -> some View {
        Button {
            if entry.isDirectory { navigate(to: entry.path) } else { download(entry) }
        } label: {
            HStack(spacing: 12) {
                if !entry.isDirectory, let client = cachedClient, ThumbnailLoader.shared.shouldLoad(entry.name, size: entry.size) {
                    FileThumbnail(client: client, entry: entry)
                } else {
                    Image(systemName: entry.isDirectory ? "folder.fill" : iconName(for: entry.name))
                        .font(.system(size: 22))
                        .foregroundColor(entry.isDirectory ? .blue : .secondary)
                        .frame(width: 30)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name).foregroundColor(.primary).lineLimit(1)
                    HStack(spacing: 8) {
                        if !entry.isDirectory { Text(entry.size.fileSizeText) }
                        if let modified = entry.modified { Text(formatDate(modified)) }
                    }
                    .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                if entry.isDirectory { Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { deleteTarget = entry; showDeleteConfirm = true } label: { Label("删除", systemImage: "trash") }
            Button { textInputMode = .rename(entry) } label: { Label("重命名", systemImage: "pencil") }.tint(.orange)
            if entry.isDirectory {
                Button {
                    bookmarks.toggleFavorite(entry.path)
                } label: {
                    Label(bookmarks.isFavorite(entry.path) ? "取消收藏" : "收藏",
                          systemImage: bookmarks.isFavorite(entry.path) ? "star.slash" : "star")
                }.tint(.yellow)
            }
        }
        .swipeActions(edge: .leading) {
            if !entry.isDirectory {
                Button { download(entry) } label: { Label("下载", systemImage: "arrow.down.circle") }.tint(.green)
            }
        }
        // 长按菜单：页面可左右滑动时 swipeActions 会被翻页手势抢，用长按菜单保底
        .contextMenu {
            Button(role: .destructive) {
                deleteTarget = entry
                showDeleteConfirm = true
            } label: { Label("删除", systemImage: "trash") }
            Button {
                deleteTarget = entry
                showForceDelete = true
            } label: { Label("强制删除", systemImage: "trash.slash") }
            Button { textInputMode = .rename(entry) } label: { Label("重命名", systemImage: "pencil") }
            if entry.isDirectory {
                Button {
                    bookmarks.toggleFavorite(entry.path)
                } label: {
                    Label(bookmarks.isFavorite(entry.path) ? "取消收藏" : "收藏",
                          systemImage: bookmarks.isFavorite(entry.path) ? "star.slash" : "star")
                }
            }
        }
    }

    // MARK: 操作

    @State private var cachedClient: WebDAVClient?

    private func currentProfile() -> ServerProfile? { store.current }

    @MainActor
    private func load() async {
        guard let profile = currentProfile() else { return }
        isLoading = true
        errorMessage = nil
        if let resolved = await makeResolvedClient(for: profile) {
            cachedClient = resolved.client
            do {
                entries = try await resolved.client.list(path)
            } catch {
                entries = []
                errorMessage = error.localizedDescription
            }
        } else {
            cachedClient = nil
            entries = []
            errorMessage = "无法连接服务器：LAN 和公网都不通（检查网络或电脑是否开机）"
        }
        isLoading = false
    }

    private func navigate(to newPath: String) {
        path = newPath
        if !newPath.isEmpty { bookmarks.addRecent(newPath) }
        Task { await load() }
    }

    private func shortcutRow(_ storedPath: String, systemImage: String, tint: Color) -> some View {
        Button { navigate(to: storedPath) } label: {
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
        guard let profile = currentProfile(), let resolved = await makeResolvedClient(for: profile) else { return }
        let target = path.isEmpty ? name : path + "/" + name
        do { try await resolved.client.createFolder(target); await load() }
        catch { show(message: error.localizedDescription) }
    }

    private func rename(_ entry: RemoteEntry, to name: String) async {
        guard let profile = currentProfile(), let resolved = await makeResolvedClient(for: profile) else {
            show(message: "无法连接服务器，重命名失败")
            return
        }
        let parent = (entry.path as NSString).deletingLastPathComponent
        let target = parent.isEmpty ? name : parent + "/" + name
        let client = resolved.client

        // 先尝试服务器端 MOVE（最快）；失败则文件走“下载→改新名上传→删旧”兜底。
        do {
            try await client.move(from: entry.path, to: target)
            await load()
            show(message: "已重命名为「\(name)」")
            return
        } catch {
            if entry.isDirectory {
                show(message: "重命名失败：\(error.localizedDescription)")
                return
            }
        }
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + entry.name)
            try await client.download(path: entry.path, to: tmp)
            try await client.upload(fileURL: tmp, to: target)
            try? FileManager.default.removeItem(at: tmp)
            try await client.delete(path: entry.path)
            await load()
            show(message: "已重命名为「\(name)」（通过复制方式）")
        } catch {
            show(message: "重命名失败：\(error.localizedDescription)")
        }
    }

    private func deleteEntry(_ entry: RemoteEntry, recursive: Bool = false) async {
        guard let profile = currentProfile(), let resolved = await makeResolvedClient(for: profile) else {
            show(message: "无法连接服务器，删除失败")
            return
        }
        do {
            try await resolved.client.delete(path: entry.path, recursive: recursive)
            await load()
            show(message: "已删除「\(entry.name)」")
        } catch {
            show(message: "删除失败「\(entry.name)」：" + error.localizedDescription)
        }
    }

    private func download(_ entry: RemoteEntry) {
        guard let profile = currentProfile() else { return }
        Task { await DownloadManager.shared.enqueue(entry: entry, profile: profile) }
        show(message: "已加入下载，去「传输」查看进度")
    }

    private func handlePicked(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard let profile = currentProfile() else { show(message: "请先在设置里添加服务器"); return }
        // DocumentPicker 用 asCopy=true，拿到的就是 App 沙盒内可直接读的临时文件，无需安全作用域。
        // 先同步拷到我们自己的 Incoming 目录（后台上传需要稳定路径），再入队。
        var localFiles: [(url: URL, name: String)] = []
        var failed = 0
        for url in urls {
            do {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Incoming", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let local = folder.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
                if FileManager.default.fileExists(atPath: local.path) { try FileManager.default.removeItem(at: local) }
                try FileManager.default.copyItem(at: url, to: local)
                localFiles.append((local, url.lastPathComponent))
            } catch {
                failed += 1
            }
        }
        if localFiles.isEmpty {
            show(message: "上传失败：无法读取所选文件\(failed > 0 ? "（\(failed) 个读取失败）" : "")")
            return
        }
        show(message: "已选择 \(localFiles.count) 个文件，正在连接服务器上传…")
        Task { @MainActor in
            guard let resolved = await makeResolvedClient(for: profile) else {
                show(message: "无法连接服务器（LAN/公网都不通），文件已保留，稍后重试")
                return
            }
            var queued = 0
            for item in localFiles {
                let target = path.isEmpty ? item.name : path + "/" + item.name
                uploader.enqueue(localURL: item.url, remotePath: target, profile: profile,
                                 baseURL: resolved.endpoint.url, name: item.name)
                queued += 1
            }
            show(message: "已开始上传 \(queued) 个到「传输」页查看进度（后台传输，锁屏也继续）")
        }
    }

    private func show(message text: String) {
        message = text
        showMessage = true
    }

    private func iconName(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "gif", "webp", "bmp": return "photo"
        case "mp4", "mov", "mkv", "avi", "m4v": return "video"
        case "mp3", "wav", "m4a", "flac", "aac": return "music.note"
        case "pdf": return "doc.richtext"
        case "zip", "rar", "7z", "tar", "gz": return "archivebox"
        case "txt", "md", "json", "xml", "swift", "py", "js", "html", "css": return "doc.text"
        default: return "doc"
        }
    }
}

// MARK: - 系统文件选择器（比 SwiftUI fileImporter 稳定，asCopy=true 直接拿到本地可读副本）

struct DocumentPickerView: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {}
    }
}

// MARK: - 相册选择器（从「照片」里选图片/视频上传）

struct PhotoPickerView: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .any(of: [.images, .videos])
        config.selectionLimit = 0
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else { onPick([]); return }
            let group = DispatchGroup()
            let lock = NSLock()
            var urls: [URL] = []
            let baseFolder = FileManager.default.temporaryDirectory
                .appendingPathComponent("PhotoPicker-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: baseFolder, withIntermediateDirectories: true)
            for (index, result) in results.enumerated() {
                let provider = result.itemProvider
                let typeId = provider.registeredTypeIdentifiers.first ?? UTType.image.identifier
                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                    defer { group.leave() }
                    guard let url = url else { return }
                    var name = url.lastPathComponent
                    if name.isEmpty { name = "photo-\(index).\(url.pathExtension.isEmpty ? "jpg" : url.pathExtension)" }
                    let dst = baseFolder.appendingPathComponent(name)
                    do {
                        if FileManager.default.fileExists(atPath: dst.path) { try FileManager.default.removeItem(at: dst) }
                        try FileManager.default.copyItem(at: url, to: dst)
                        lock.lock(); urls.append(dst); lock.unlock()
                    } catch {}
                }
            }
            group.notify(queue: .main) { self.onPick(urls) }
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
            Form { TextField(placeholder, text: $text).textInputAutocapitalization(.never).autocorrectionDisabled() }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("确定") {
                            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !value.isEmpty { onDone(value) }
                            dismiss()
                        }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
        }
        .presentationDetents([.height(200)])
    }
}

// MARK: - 下载管理（前台，断点续传+重试）

struct DownloadTask: Identifiable {
    enum Status: Equatable { case waiting, running, done, failed }
    let id: UUID
    let name: String
    let remotePath: String
    var progress: Double
    var status: Status
    var message: String?
    var savedURL: URL?
    var profile: ServerProfile?
    var destination: URL?     // 固定下来，重试才能继续用同一个 .part 断点续传

    init(id: UUID = UUID(), name: String, remotePath: String,
         progress: Double = 0, status: Status = .waiting, message: String? = nil,
         savedURL: URL? = nil, profile: ServerProfile? = nil, destination: URL? = nil) {
        self.id = id; self.name = name; self.remotePath = remotePath
        self.progress = progress; self.status = status; self.message = message
        self.savedURL = savedURL; self.profile = profile; self.destination = destination
    }
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()
    @Published var tasks: [DownloadTask] = []

    func enqueue(entry: RemoteEntry, profile: ServerProfile) async {
        // 同一个文件已经在下载/等待中，就不要重复排队（否则会出现多条同名任务）
        if tasks.contains(where: { $0.remotePath == entry.path && ($0.status == .waiting || $0.status == .running) }) {
            return
        }
        let task = DownloadTask(name: entry.name, remotePath: entry.path, profile: profile)
        tasks.insert(task, at: 0)
        await perform(id: task.id, entry: entry, profile: profile)
    }

    func clearFinished() { tasks.removeAll { $0.status == .done || $0.status == .failed } }

    /// 失败后手动重试（从 .part 断点续传）。
    func retry(_ taskID: UUID) {
        guard let task = tasks.first(where: { $0.id == taskID }),
              task.status == .failed, let profile = task.profile else { return }
        let entry = RemoteEntry(path: task.remotePath, name: task.name,
                                isDirectory: false, size: 0, modified: nil, etag: "")
        update(taskID) { $0.status = .waiting; $0.message = nil }
        Task {
            await EndpointResolver.shared.invalidate(profile.id)
            await perform(id: taskID, entry: entry, profile: profile)
        }
    }

    private func perform(id: UUID, entry: RemoteEntry, profile: ServerProfile) async {
        // 目标路径在重试间必须一致（断点续传靠同名的 .part 文件）
        let target: URL
        if let saved = tasks.first(where: { $0.id == id })?.destination {
            target = saved
        } else {
            let t = downloadDestination(name: entry.name)
            update(id) { $0.destination = t }
            target = t
        }
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            update(id) { $0.status = .running }
            if let resolved = await makeResolvedClient(for: profile) {
                let bg = UIApplication.shared.beginBackgroundTask(withName: "Download")
                do {
                    try await resolved.client.download(path: entry.path, to: target) { [weak self] value in
                        Task { @MainActor in self?.update(id) { $0.progress = value } }
                    }
                    if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) }
                    update(id) { $0.status = .done; $0.progress = 1; $0.savedURL = target; $0.message = nil }
                    return
                } catch {
                    if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) }
                    // 网络出错：清掉端点缓存，下次重试重新探测（WiFi↔蜂窝切换后能立即恢复）
                    await EndpointResolver.shared.invalidate(profile.id)
                    if attempt == maxAttempts {
                        update(id) { $0.status = .failed; $0.message = "下载失败（已重试 \(maxAttempts) 次）：" + error.localizedDescription }
                        return
                    }
                    update(id) { $0.message = "网络断开，\(attempt) 秒后自动续传…" }
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
                }
            } else {
                await EndpointResolver.shared.invalidate(profile.id)
                if attempt == maxAttempts {
                    let hint = profile.publicURL.isEmpty
                        ? "无法连接服务器（LAN 不通；未配置公网地址，蜂窝下无法连接）"
                        : "无法连接服务器（LAN/公网都不通，检查 Wi‑Fi 或蜂窝网络）"
                    update(id) { $0.status = .failed; $0.message = hint }
                    return
                }
                update(id) { $0.message = "连不上服务器，\(attempt * 2) 秒后重试…" }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func update(_ id: UUID, _ change: (inout DownloadTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[index])
    }

    private func downloadDestination(name: String) -> URL {
        let documents = (try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let folder = documents.appendingPathComponent("下载", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var candidate = folder.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            candidate = folder.appendingPathComponent(next)
            index += 1
        }
        return candidate
    }
}

struct TransfersView: View {
    @EnvironmentObject private var uploader: BackgroundUploader
    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        NavigationStack {
            Group {
                if uploader.items.isEmpty && downloads.tasks.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.up.arrow.down.circle").font(.system(size: 48)).foregroundColor(.secondary)
                        Text("还没有传输任务").foregroundColor(.secondary)
                    }
                } else {
                    List {
                        if !uploader.items.isEmpty {
                            Section("上传（后台）") {
                                ForEach(uploader.items) { item in
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack {
                                            Image(systemName: "arrow.up.circle.fill").foregroundColor(.blue)
                                            Text(item.name).lineLimit(1)
                                            Spacer()
                                            Text(item.state).font(.caption).foregroundColor(.secondary)
                                        }
                                        if item.state == "上传中" || item.state == "等待" {
                                            ProgressView(value: item.progress)
                                        }
                                        if let m = item.message, item.state == "失败" {
                                            Text(m).font(.caption).foregroundColor(.red)
                                        }
                                    }
                                    .padding(.vertical, 3)
                                }
                            }
                        }
                        if !downloads.tasks.isEmpty {
                            Section("下载") {
                                ForEach(downloads.tasks) { task in downloadRow(task) }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("传输")
            .toolbar {
                if !uploader.items.isEmpty || !downloads.tasks.isEmpty {
                    Button("清除已完成") { uploader.clearFinished(); downloads.clearFinished() }
                }
            }
        }
    }

    private func downloadRow(_ task: DownloadTask) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").foregroundColor(.green)
                Text(task.name).lineLimit(1)
                Spacer()
                statusIcon(task.status, progress: task.progress)
            }
            if task.status == .running || task.status == .waiting { ProgressView(value: task.progress) }
            HStack {
                Text(task.remotePath).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                Spacer()
                if task.status == .done, let url = task.savedURL {
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }.buttonStyle(.borderless)
                }
            }
            if task.status == .failed {
                HStack {
                    if let m = task.message { Text(m).font(.caption).foregroundColor(.red) }
                    Spacer()
                    Button("重试") { downloads.retry(task.id) }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            } else if let m = task.message {
                Text(m).font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func statusIcon(_ status: DownloadTask.Status, progress: Double) -> some View {
        switch status {
        case .waiting: Text("等待").font(.caption).foregroundColor(.secondary)
        case .running: Text("\(Int(progress * 100))%").font(.caption).foregroundColor(.blue)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundColor(.red)
        }
    }
}

// MARK: - 相册备份（含 BGTask 定时）

struct BackupConfig: Codable {
    var serverID: UUID
    var name: String
    var lanURL: String
    var publicURL: String
    var username: String
    var folder: String
    var onlyWifi: Bool
}

final class PhotoChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    var onChange: (() -> Void)?
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }
}

@MainActor
final class PhotoBackupManager: ObservableObject {
    static let shared = PhotoBackupManager()
    static let bgTaskID = "com.colin.iphoneDrive.backup"

    @Published var isRunning = false
    @Published var total = 0
    @Published var finished = 0
    @Published var failed = 0
    @Published var currentName = ""
    @Published var lastError: String?
    @Published var lastBackupDate: Date?
    @Published var uploadedCount: Int = 0

    private var worker: Task<Void, Never>?
    private let uploadedKey = "iphoneDrive.uploadedAssets.v2"
    private let lastDateKey = "iphoneDrive.lastBackupDate"
    private let configKey = "iphoneDrive.backupConfig"
    private let observer = PhotoChangeObserver()
    private var observerRegistered = false

    private init() {
        if let t = UserDefaults.standard.object(forKey: lastDateKey) as? Date { lastBackupDate = t }
        uploadedCount = (UserDefaults.standard.dictionary(forKey: uploadedKey) as? [String: String])?.count ?? 0
    }

    // MARK: 配置

    func saveConfig(_ config: BackupConfig) {
        if let data = try? JSONEncoder().encode(config) { UserDefaults.standard.set(data, forKey: configKey) }
    }

    func loadConfig() -> BackupConfig? {
        guard let data = UserDefaults.standard.data(forKey: configKey) else { return nil }
        return try? JSONDecoder().decode(BackupConfig.self, from: data)
    }

    // MARK: 手动备份

    func startManual(profile: ServerProfile, folder: String, onlyWifi: Bool) {
        let config = BackupConfig(serverID: profile.id, name: profile.name, lanURL: profile.lanURL,
                                  publicURL: profile.publicURL, username: profile.username,
                                  folder: folder, onlyWifi: onlyWifi)
        saveConfig(config)
        guard !isRunning else { return }
        isRunning = true
        total = 0; finished = 0; failed = 0; currentName = ""; lastError = nil
        worker = Task { [weak self] in
            guard let self else { return }
            await self.run(config: config)
        }
    }

    func stop() { worker?.cancel(); worker = nil; isRunning = false }

    func clearCache() {
        UserDefaults.standard.removeObject(forKey: uploadedKey)
        UserDefaults.standard.removeObject(forKey: lastDateKey)
        uploadedCount = 0
        lastBackupDate = nil
    }

    // MARK: 后台定时

    func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.bgTaskID, using: nil) { task in
            guard let task = task as? BGProcessingTask else { return }
            Task { @MainActor in
                PhotoBackupManager.shared.handleBackgroundTask(task)
            }
        }
    }

    func reschedule() {
        let request = BGProcessingTaskRequest(identifier: Self.bgTaskID)
        request.requiresExternalPower = false
        request.requiresNetworkConnectivity = true
        try? BGTaskScheduler.shared.submit(request)
    }

    private func handleBackgroundTask(_ task: BGProcessingTask) {
        reschedule()
        guard let config = loadConfig() else { task.setTaskCompleted(success: false); return }
        let job = Task { @MainActor in
            await self.run(config: config)
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { job.cancel() }
    }

    // MARK: 核心

    private func run(config: BackupConfig) async {
        defer { isRunning = false }
        if config.onlyWifi && NetworkMonitor.shared.isCellular {
            lastError = "已开启仅 Wi-Fi，当前是蜂窝，跳过备份"
            return
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            lastError = "没有相册访问权限，请到 设置 > 隐私 > 照片 中开启"
            return
        }
        var profile = ServerProfile(id: config.serverID, name: config.name, lanURL: config.lanURL,
                                    publicURL: config.publicURL, username: config.username,
                                    password: Keychain.load(passwordFor: config.serverID.uuidString) ?? "",
                                    publicFolder: config.folder, allowCellularUpload: true)
        if profile.password.isEmpty { profile.password = "" }
        guard let resolved = await makeResolvedClient(for: profile) else {
            lastError = "无法连接服务器"
            return
        }
        let client = resolved.client
        let remoteFolder = config.folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        do { try await client.createFolderIfNeeded(remoteFolder) }
        catch { lastError = "创建远程文件夹失败：" + error.localizedDescription; return }

        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let result = PHAsset.fetchAssets(with: options)
        var assets: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in assets.append(asset) }
        total = assets.count
        var uploaded = (UserDefaults.standard.dictionary(forKey: uploadedKey) as? [String: String]) ?? [:]
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "PhotoBackup")
        defer { if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) } }
        for asset in assets {
            if Task.isCancelled { break }
            let identifier = asset.localIdentifier
            if uploaded[identifier] != nil { finished += 1; continue }
            currentName = asset.creationDate.map { Self.dateFormatter.string(from: $0) } ?? "照片"
            do {
                let exported = try await Self.export(asset)
                defer { try? FileManager.default.removeItem(at: exported.url) }
                let remotePath = remoteFolder.isEmpty ? exported.name : remoteFolder + "/" + exported.name
                try await client.upload(fileURL: exported.url, to: remotePath)
                uploaded[identifier] = remotePath
                UserDefaults.standard.set(uploaded, forKey: uploadedKey)
                finished += 1
                uploadedCount = uploaded.count
            } catch {
                failed += 1
                lastError = error.localizedDescription
            }
        }
        currentName = ""
        lastBackupDate = Date()
        UserDefaults.standard.set(lastBackupDate, forKey: lastDateKey)
    }

    private static func export(_ asset: PHAsset) async throws -> (url: URL, name: String) {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .photo || $0.type == .fullSizeVideo }) ?? resources.first else {
            throw NSError(domain: "iPhoneDrive", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法读取照片资源"])
        }
        let stamp = dateFormatter.string(from: asset.creationDate ?? Date())
        let name = stamp + "_" + resource.originalFilename
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: destination, options: nil) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        return (destination, name)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"; return f
    }()

    // MARK: 自动（前台监听新照片）

    func setAuto(_ enabled: Bool, profile: ServerProfile, folder: String, onlyWifi: Bool) {
        if enabled {
            saveConfig(BackupConfig(serverID: profile.id, name: profile.name, lanURL: profile.lanURL,
                                    publicURL: profile.publicURL, username: profile.username,
                                    folder: folder, onlyWifi: onlyWifi))
            reschedule()
            if !observerRegistered {
                observer.onChange = { [weak self] in
                    Task { @MainActor in
                        guard let self, !self.isRunning, let config = self.loadConfig() else { return }
                        self.isRunning = true
                        self.total = 0; self.finished = 0; self.failed = 0
                        await self.run(config: config)
                    }
                }
                PHPhotoLibrary.shared().register(observer)
                observerRegistered = true
            }
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.bgTaskID)
            if observerRegistered { PHPhotoLibrary.shared().unregisterChangeObserver(observer); observerRegistered = false }
        }
    }
}

struct PhotoBackupView: View {
    @EnvironmentObject private var store: ServerStore
    @EnvironmentObject private var backup: PhotoBackupManager
    @AppStorage("photoBackupFolder") private var folder = "iPhoneDrive"
    @AppStorage("photoAutoBackup") private var autoBackup = false
    @AppStorage("photoOnlyWifi") private var onlyWifi = true

    var body: some View {
        NavigationStack {
            Form {
                Section("目标") {
                    HStack { Text("服务器"); Spacer(); Text(store.current?.name ?? "未选择").foregroundColor(.secondary) }
                    TextField("远程文件夹", text: $folder).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section {
                    Toggle("自动备份新照片", isOn: $autoBackup)
                        .onChange(of: autoBackup) { value in
                            if let profile = store.current {
                                backup.setAuto(value, profile: profile, folder: folder, onlyWifi: onlyWifi)
                            }
                        }
                    Toggle("仅 Wi-Fi 上传", isOn: $onlyWifi)
                } footer: {
                    Text("自动备份会在 App 前台且相册有新照片时触发，也会尝试用系统后台任务定期执行（受系统调度限制）。")
                }
                Section("状态") {
                    HStack { Text("已备份"); Spacer(); Text("\(backup.uploadedCount) 项").foregroundColor(.secondary) }
                    if let date = backup.lastBackupDate {
                        HStack { Text("上次备份"); Spacer(); Text(formatDate(date)).foregroundColor(.secondary) }
                    }
                    if backup.isRunning {
                        ProgressView(value: Double(backup.finished), total: Double(max(backup.total, 1)))
                        HStack {
                            Text("已备份 \(backup.finished)/\(backup.total)")
                            Spacer()
                            if backup.failed > 0 { Text("失败 \(backup.failed)").foregroundColor(.red) }
                        }.font(.caption)
                        if !backup.currentName.isEmpty {
                            Text(backup.currentName).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }
                    } else {
                        Text("待机").foregroundColor(.secondary)
                    }
                    if let error = backup.lastError { Text(error).font(.caption).foregroundColor(.red) }
                }
                Section {
                    Button {
                        if backup.isRunning {
                            backup.stop()
                        } else if let profile = store.current {
                            backup.startManual(profile: profile, folder: folder, onlyWifi: onlyWifi)
                        }
                    } label: {
                        Text(backup.isRunning ? "停止备份" : "立即备份相册")
                            .frame(maxWidth: .infinity)
                            .foregroundColor(backup.isRunning ? .red : .blue)
                    }
                    .disabled(store.current == nil)
                }
            }
            .navigationTitle("备份")
        }
    }
}

// MARK: - 设置

struct SettingsView: View {
    @EnvironmentObject private var store: ServerStore

    @State private var showEditor = false
    @State private var editingProfile: ServerProfile?
    @State private var message = ""
    @State private var showMessage = false
    @State private var domains: [NSFileProviderDomain] = []
    @State private var working = false

    var body: some View {
        NavigationStack {
            List {
                Section("服务器") {
                    ForEach(store.profiles) { profile in
                        Button { editingProfile = profile; showEditor = true } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(profile.name).foregroundColor(.primary)
                                    Text("LAN: \(profile.lanURL)").font(.caption).foregroundColor(.secondary)
                                    if !profile.publicURL.isEmpty {
                                        Text("公网: \(profile.publicURL)").font(.caption2).foregroundColor(.secondary)
                                    }
                                }
                                Spacer()
                                if profile.id == store.current?.id {
                                    Image(systemName: "checkmark.circle.fill").foregroundColor(.blue)
                                }
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) { store.delete(profile); refreshDomains() } label: { Label("删除", systemImage: "trash") }
                        }
                    }
                    Button { editingProfile = nil; showEditor = true } label: { Label("添加服务器", systemImage: "plus.circle") }
                }

                Section("文件 App 集成") {
                    if let profile = store.current {
                        Button { addCurrentToFiles(profile) } label: {
                            Label("把「\(profile.name)」添加到文件 App", systemImage: "folder.badge.plus")
                        }.disabled(working)
                    }
                    ForEach(domains, id: \.identifier.rawValue) { domain in
                        HStack {
                            Image(systemName: "folder"); Text(domain.displayName); Spacer()
                            Button("移除") { removeDomain(domain) }.foregroundColor(.red)
                        }
                    }
                    Text("添加后打开「文件」App → 浏览 → 右上角 ••• → 编辑 → 打开对应位置。若签名没签 .appex 可能失败。")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section("维护") {
                    Button(role: .destructive) {
                        PhotoBackupManager.shared.clearCache()
                        message = "已清除缓存与备份记录"
                        showMessage = true
                    } label: { Label("清除缓存", systemImage: "trash.slash") }
                }

                Section("Windows 电脑端") {
                    Text("1. 安装 rclone（单文件 exe）\n2. 运行：\nrclone serve webdav \"X:\\Files\" --addr :8080 --user iphone --pass 你的密码\n3. 手机 LAN 地址填 http://电脑IP:8080；公网需做端口映射/DDNS。")
                        .font(.caption).textSelection(.enabled)
                }

                Section("安全提醒") {
                    Text("当前用 HTTP + Basic 认证，密码在公网是明文。仅建议自用、密码不与其他账号复用。要更安全：给 rclone 配自签 TLS 并把 App 改成 https，或用 Cloudflare 代理套一层 HTTPS。")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section("关于") {
                    HStack { Text("版本"); Spacer(); Text("2.0").foregroundColor(.secondary) }
                    Text("iPhoneDrive · 双端点 WebDAV + 后台传输 + 相册备份").font(.caption).foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .sheet(isPresented: $showEditor) {
                ServerEditorView(profile: editingProfile) { saved in
                    store.upsert(saved)
                    store.save()
                    Task { await EndpointResolver.shared.invalidate(saved.id) }
                    refreshDomains()
                }
            }
            .alert("提示", isPresented: $showMessage) { Button("好") {} } message: { Text(message) }
            .onAppear { refreshDomains() }
        }
    }

    private func addCurrentToFiles(_ profile: ServerProfile) {
        working = true
        FileProviderRegistrar.add(profile: profile) { result in
            working = false
            switch result {
            case .success: message = "已添加，请到「文件」App 里打开"
            case .failure(let error): message = "添加失败：" + error.localizedDescription
            }
            showMessage = true
            refreshDomains()
        }
    }

    private func removeDomain(_ domain: NSFileProviderDomain) {
        FileProviderRegistrar.remove(domainID: domain.identifier.rawValue) { result in
            if case .failure(let error) = result { message = "移除失败：" + error.localizedDescription; showMessage = true }
            refreshDomains()
        }
    }

    private func refreshDomains() {
        FileProviderRegistrar.loadDomains { list in domains = list }
    }
}

struct ServerEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let original: ServerProfile?
    let onSave: (ServerProfile) -> Void

    @State private var name: String
    @State private var lanURL: String
    @State private var publicURL: String
    @State private var username: String
    @State private var password: String
    @State private var publicFolder: String
    @State private var allowCellular: Bool
    @State private var testing = false
    @State private var testResult: String?

    init(profile: ServerProfile?, onSave: @escaping (ServerProfile) -> Void) {
        self.original = profile
        self.onSave = onSave
        _name = State(initialValue: profile?.name ?? "")
        _lanURL = State(initialValue: profile?.lanURL ?? "http://192.168.137.1:8080")
        _publicURL = State(initialValue: profile?.publicURL ?? "")
        _username = State(initialValue: profile?.username ?? "iphone")
        _password = State(initialValue: profile?.password ?? "")
        _publicFolder = State(initialValue: profile?.publicFolder ?? "iPhoneDrive")
        _allowCellular = State(initialValue: profile?.allowCellularUpload ?? true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("名称") { TextField("例如：家里 100G", text: $name) }
                Section("端点") {
                    TextField("LAN: http://192.168.137.1:8080", text: $lanURL)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("公网: http://myiphone.dynv6.net:8080", text: $publicURL)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("IPv6 写法：http://[2409:xxxx::1]:8080").font(.caption).foregroundColor(.secondary)
                }
                Section("账号") {
                    TextField("用户名", text: $username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("密码", text: $password)
                }
                Section {
                    Toggle("允许蜂窝上传", isOn: $allowCellular)
                }
                Section {
                    Button { testConnection() } label: {
                        HStack { Text("测试连接"); if testing { Spacer(); ProgressView() } }
                    }.disabled(testing)
                    if let testResult {
                        Text(testResult).font(.caption).foregroundColor(testResult.hasPrefix("连接成功") ? .green : .red)
                    }
                }
                Section("相册备份") { TextField("远程文件夹", text: $publicFolder) }
            }
            .navigationTitle(original == nil ? "添加服务器" : "编辑服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { save() } }
            }
        }
    }

    private func testConnection() {
        var profile = original ?? ServerProfile()
        profile.name = name; profile.lanURL = lanURL; profile.publicURL = publicURL
        profile.username = username; profile.password = password
        let trimmedLan = lanURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLan.isEmpty else { testResult = "LAN 地址不能为空"; return }
        testing = true; testResult = nil
        Task {
            await EndpointResolver.shared.invalidate(profile.id)
            if let resolved = await makeResolvedClient(for: profile) {
                do {
                    let count = try await resolved.client.testConnection()
                    testResult = "连接成功（\(resolved.endpoint.isLAN ? "LAN" : "公网")），根目录 \(count) 项"
                } catch {
                    testResult = "连接失败：" + error.localizedDescription
                }
            } else {
                testResult = "连接失败：LAN 和公网都不通"
            }
            testing = false
        }
    }

    private func save() {
        var profile = original ?? ServerProfile()
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.name = trimmedName.isEmpty ? "我的电脑" : trimmedName
        profile.lanURL = lanURL.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.publicURL = publicURL.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.username = username
        profile.password = password
        let trimmedFolder = publicFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.publicFolder = trimmedFolder.isEmpty ? "iPhoneDrive" : trimmedFolder
        profile.allowCellularUpload = allowCellular
        onSave(profile)
        dismiss()
    }
}

// MARK: - 小工具

extension Int64 {
    var fileSizeText: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}

private let displayDateFormatter: DateFormatter = {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f
}()

func formatDate(_ date: Date) -> String { displayDateFormatter.string(from: date) }
