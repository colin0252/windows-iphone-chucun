import FileProvider
import UniformTypeIdentifiers
import Foundation

// MARK: - File Provider 扩展

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain
    private let config: ExtensionConfig?
    private let client: WebDAVClient?

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        let identifier = domain.identifier.rawValue
        let loaded = SharedStore.loadConfig(domainID: identifier)
            ?? ExtensionConfig.decode(domainIdentifier: identifier)
        self.config = loaded
        if let loaded {
            self.client = WebDAVClient(baseURLString: loaded.primaryURLString,
                                       username: loaded.username,
                                       password: loaded.password)
        } else {
            self.client = nil
        }
        super.init()
    }

    func invalidate() {}

    // MARK: 单个条目信息

    func item(for identifier: NSFileProviderItemIdentifier,
              request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        if identifier == .rootContainer {
            completionHandler(Item.makeRoot(displayName: config?.name ?? "iPhoneDrive"), nil)
            return Progress()
        }
        guard let client else {
            completionHandler(nil, NSFileProviderError(.notAuthenticated))
            return Progress()
        }
        let itemPath = Self.path(for: identifier)
        Task {
            do {
                if let entry = try await client.entry(at: itemPath) {
                    completionHandler(Item(entry: entry), nil)
                } else {
                    completionHandler(nil, NSFileProviderError(.noSuchItem))
                }
            } catch {
                completionHandler(nil, Self.mapped(error))
            }
        }
        return Progress()
    }

    // MARK: 下载内容

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier,
                       version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        guard let client else {
            completionHandler(nil, nil, NSFileProviderError(.notAuthenticated))
            return progress
        }
        let itemPath = Self.path(for: itemIdentifier)
        Task {
            do {
                guard let entry = try await client.entry(at: itemPath), !entry.isDirectory else {
                    completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
                    return
                }
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("fp-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let destination = folder.appendingPathComponent(entry.name)
                try await client.download(path: itemPath, to: destination)
                progress.completedUnitCount = 100
                completionHandler(destination, Item(entry: entry), nil)
            } catch {
                completionHandler(nil, nil, Self.mapped(error))
            }
        }
        return progress
    }

    // MARK: 新建

    func createItem(basedOn itemTemplate: NSFileProviderItem,
                    fields: NSFileProviderItemFields,
                    contents url: URL?,
                    options: NSFileProviderCreateItemOptions = [],
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        guard let client else {
            completionHandler(nil, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }
        let parentPath = Self.path(for: itemTemplate.parentItemIdentifier)
        let newPath = Self.join(parentPath, itemTemplate.filename)
        let isDirectory = itemTemplate.contentType?.conforms(to: .folder) ?? false
        Task {
            do {
                if let url, !isDirectory {
                    try await client.upload(fileURL: url, to: newPath)
                } else {
                    try await client.createFolderIfNeeded(newPath)
                }
                let item = Item(path: newPath,
                                name: itemTemplate.filename,
                                isDirectory: isDirectory,
                                size: 0,
                                modified: Date(),
                                etag: "")
                completionHandler(item, [], false, nil)
            } catch {
                completionHandler(nil, [], false, Self.mapped(error))
            }
        }
        return Progress()
    }

    // MARK: 修改（重命名 / 移动 / 覆盖保存）

    func modifyItem(_ item: NSFileProviderItem,
                    baseVersion version: NSFileProviderItemVersion,
                    changedFields: NSFileProviderItemFields,
                    contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions = [],
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        guard let client else {
            completionHandler(nil, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }
        let oldPath = Self.path(for: item.itemIdentifier)
        let newParentPath = Self.path(for: item.parentItemIdentifier)
        let newPath = Self.join(newParentPath, item.filename)
        let isDirectory = item.contentType?.conforms(to: .folder) ?? false
        Task {
            do {
                if oldPath != newPath {
                    try await client.move(from: oldPath, to: newPath)
                }
                if let newContents {
                    try await client.upload(fileURL: newContents, to: newPath)
                }
                let updated = Item(path: newPath,
                                   name: item.filename,
                                   isDirectory: isDirectory,
                                   size: 0,
                                   modified: Date(),
                                   etag: "")
                completionHandler(updated, [], false, nil)
            } catch {
                completionHandler(nil, [], false, Self.mapped(error))
            }
        }
        return Progress()
    }

    // MARK: 删除

    func deleteItem(identifier: NSFileProviderItemIdentifier,
                    baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions = [],
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        guard let client else {
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }
        let itemPath = Self.path(for: identifier)
        Task {
            do {
                try await client.delete(path: itemPath)
                completionHandler(nil)
            } catch {
                completionHandler(Self.mapped(error))
            }
        }
        return Progress()
    }

    // MARK: 枚举

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier,
                    request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        guard let client else {
            throw NSFileProviderError(.notAuthenticated)
        }
        return FileProviderEnumerator(client: client, container: containerItemIdentifier)
    }

    // MARK: 工具

    static func path(for identifier: NSFileProviderItemIdentifier) -> String {
        let raw = identifier.rawValue
        if raw.hasPrefix("p:") {
            return String(raw.dropFirst(2))
        }
        return ""
    }

    static func join(_ parent: String, _ name: String) -> String {
        parent.isEmpty ? name : parent + "/" + name
    }

    static func mapped(_ error: Error) -> Error {
        guard let webDAVError = error as? WebDAVError else { return error }
        switch webDAVError {
        case .http(let code):
            switch code {
            case 401, 403:
                return NSFileProviderError(.notAuthenticated)
            case 404:
                return NSFileProviderError(.noSuchItem)
            case 507:
                return NSFileProviderError(.insufficientQuota)
            default:
                return NSFileProviderError(.serverUnreachable)
            }
        case .invalidURL, .badResponse:
            return NSFileProviderError(.serverUnreachable)
        case .cancelled:
            return NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError, userInfo: nil)
        }
    }
}

// MARK: - 枚举器

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let client: WebDAVClient
    private let container: NSFileProviderItemIdentifier

    init(client: WebDAVClient, container: NSFileProviderItemIdentifier) {
        self.client = client
        self.container = container
        super.init()
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver,
                        startingAt page: NSFileProviderPage) {
        let path = container == .rootContainer ? "" : FileProviderExtension.path(for: container)
        Task {
            do {
                let entries = try await client.list(path)
                let items: [NSFileProviderItem] = entries.map { Item(entry: $0) }
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(FileProviderExtension.mapped(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver,
                          from anchor: NSFileProviderSyncAnchor) {
        let path = container == .rootContainer ? "" : FileProviderExtension.path(for: container)
        Task {
            do {
                let entries = try await client.list(path)
                let items: [NSFileProviderItem] = entries.map { Item(entry: $0) }
                if !items.isEmpty {
                    observer.didUpdate(items)
                }
                observer.finishEnumeratingChanges(upTo: Self.anchor, moreComing: false)
            } catch {
                observer.finishEnumeratingWithError(FileProviderExtension.mapped(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(Self.anchor)
    }

    private static let anchor = NSFileProviderSyncAnchor(rawValue: Data("v1".utf8))
}

// MARK: - Item

final class Item: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let contentModificationDate: Date?
    let itemVersion: NSFileProviderItemVersion
    let capabilities: NSFileProviderItemCapabilities

    init(path: String,
         name: String,
         isDirectory: Bool,
         size: Int64,
         modified: Date?,
         etag: String,
         isRoot: Bool = false) {
        if isRoot {
            itemIdentifier = .rootContainer
            parentItemIdentifier = .rootContainer
        } else {
            itemIdentifier = NSFileProviderItemIdentifier(rawValue: "p:" + path)
            let parent = (path as NSString).deletingLastPathComponent
            parentItemIdentifier = parent.isEmpty
                ? .rootContainer
                : NSFileProviderItemIdentifier(rawValue: "p:" + parent)
        }
        filename = name
        if isDirectory {
            contentType = .folder
        } else {
            let ext = (name as NSString).pathExtension
            contentType = UTType(filenameExtension: ext) ?? .data
        }
        documentSize = isDirectory ? nil : NSNumber(value: size)
        contentModificationDate = modified
        let versionText = "\(etag)|\(size)|\(modified?.timeIntervalSince1970 ?? 0)"
        let versionData = Data(versionText.utf8.prefix(128))
        itemVersion = NSFileProviderItemVersion(contentVersion: versionData,
                                               metadataVersion: versionData)
        if isRoot {
            capabilities = [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems]
        } else if isDirectory {
            capabilities = [.allowsReading, .allowsContentEnumerating, .allowsWriting,
                            .allowsRenaming, .allowsDeleting, .allowsAddingSubItems]
        } else {
            capabilities = [.allowsReading, .allowsWriting, .allowsRenaming, .allowsDeleting]
        }
        super.init()
    }

    convenience init(entry: RemoteEntry) {
        self.init(path: entry.path,
                  name: entry.name,
                  isDirectory: entry.isDirectory,
                  size: entry.size,
                  modified: entry.modified,
                  etag: entry.etag)
    }

    static func makeRoot(displayName: String) -> Item {
        Item(path: "",
             name: displayName,
             isDirectory: true,
             size: 0,
             modified: nil,
             etag: "",
             isRoot: true)
    }
}
