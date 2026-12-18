import Darwin
import Foundation

struct TrashedItem: Codable, Sendable {
    let original: StorageItem
    let url: URL
}

enum Cleanup {
    private static let permittedLibraryFolders = [
        "Library/Caches",
        "Library/Logs",
        "Library/Application Support/MobileSync/Backup",
        "Library/Developer/Xcode/DerivedData",
        "Library/Developer/Xcode/Archives"
    ]

    static func userPath(_ path: String) -> String {
        let prefix = StorageScanner.dataVolume + StorageScanner.home + "/"
        if path.hasPrefix(prefix) || path.hasPrefix(StorageScanner.dataVolume + "/Applications/") {
            return String(path.dropFirst(StorageScanner.dataVolume.count))
        }
        return path
    }

    static func eligible(_ item: StorageItem) -> Bool {
        let path = userPath(item.path)
        let home = StorageScanner.home
        let prefix = home + "/"
        guard let identity = item.identity,
              identity.kind == mode_t(S_IFREG) || identity.kind == mode_t(S_IFDIR) else { return false }
        let url = URL(fileURLWithPath: path)
        if url.deletingLastPathComponent().path == "/Applications" {
            return item.isDirectory && url.pathExtension.lowercased() == "app" && path != Bundle.main.bundlePath
        }
        guard path.hasPrefix(prefix) else { return false }
        let components = path.dropFirst(prefix.count).split(separator: "/")
        guard let first = components.first, first != ".Trash" else { return false }
        let protectedRoots = ["Library", "Desktop", "Documents", "Downloads", "Applications",
                              "Movies", "Music", "Pictures", "Public"]
        if components.count == 1, protectedRoots.contains(String(first)) { return false }
        if first == "Library" {
            return permittedLibraryFolders.contains { path.hasPrefix(prefix + $0 + "/") }
        }
        return true
    }

    static func trash(_ item: StorageItem) throws -> TrashedItem? {
        let path = userPath(item.path)
        let url = URL(fileURLWithPath: path, isDirectory: item.isDirectory)
        guard eligible(item),
              url.resolvingSymlinksInPath().path == path,
              FileIdentity.at(path) == item.identity,
              item.identity?.device == FileIdentity.at(StorageScanner.home)?.device else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [
                NSLocalizedDescriptionKey: "The item changed or is outside the supported cleanup locations. Scan the folder again."
            ])
        }
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        guard let destination = destination as URL? else { return nil }
        return TrashedItem(original: item, url: destination)
    }

    static func restore(_ item: TrashedItem) throws {
        let path = userPath(item.original.path)
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        let trash = item.url.path
        guard eligible(item.original),
              item.url.deletingLastPathComponent().path == StorageScanner.home + "/.Trash",
              item.url.resolvingSymlinksInPath().path == trash,
              let identity = item.original.identity,
              FileIdentity.at(trash) == identity else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [
                NSLocalizedDescriptionKey: "This item could not be verified in Trash."
            ])
        }
        guard parent.resolvingSymlinksInPath().path == parent.path,
              let destination = FileIdentity.at(parent.path),
              destination.kind == mode_t(S_IFDIR), destination.device == identity.device else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [
                NSLocalizedDescriptionKey: "The original folder is missing or has moved. Reveal the item in Trash to choose another location."
            ])
        }
        guard renamex_np(trash, path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST {
                throw CocoaError(.fileWriteFileExists, userInfo: [
                    NSLocalizedDescriptionKey: "There’s already an item at the original path. Move or rename it before restoring."
                ])
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func deleteFromTrash(_ item: TrashedItem) throws {
        let trash = StorageScanner.home + "/.Trash"
        let path = item.url.path
        guard item.url.deletingLastPathComponent().path == trash,
              item.url.resolvingSymlinksInPath().path == path,
              let identity = item.original.identity,
              FileIdentity.at(path) == identity else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [
                NSLocalizedDescriptionKey: "The item could not be verified in your Trash."
            ])
        }
        guard removefile(path, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

enum JunkCleanup {
    enum Category: String, CaseIterable, Identifiable, Sendable {
        case caches = "User cache files"
        case reports = "Crash and diagnostic reports"

        var id: Self { self }
        var days: Int { self == .caches ? 30 : 90 }
        var root: String {
            StorageScanner.home + (self == .caches ? "/Library/Caches" : "/Library/Logs/DiagnosticReports")
        }
    }

    static let previewLimit = 250

    struct Preview: Sendable {
        let items: [StorageItem]
        let matches: Int
        let skippedLocations: Int
    }

    static func discover(_ categories: Set<Category>) throws -> Preview {
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }

        var items: [StorageItem] = []
        var matches = 0
        var skipped = 0
        let now = Date()
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        func order(_ lhs: StorageItem, _ rhs: StorageItem) -> Bool {
            lhs.bytes == rhs.bytes ? lhs.path < rhs.path : lhs.bytes > rhs.bytes
        }

        for category in Category.allCases where categories.contains(category) {
            guard let root = FileIdentity.at(category.root) else {
                if errno != ENOENT { skipped += 1 }
                continue
            }
            let url = URL(fileURLWithPath: category.root, isDirectory: true)
            guard root.kind == mode_t(S_IFDIR), root.device == FileIdentity.at(StorageScanner.home)?.device,
                  url.resolvingSymlinksInPath().path == category.root,
                  let walk = manager.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                                options: [.skipsPackageDescendants, .skipsHiddenFiles],
                                                errorHandler: { _, _ in skipped += 1; return true }) else {
                skipped += 1
                continue
            }
            for case let file as URL in walk {
                try Task.checkCancellation()
                guard let properties = try? file.resourceValues(forKeys: keys) else {
                    walk.skipDescendants()
                    skipped += 1
                    continue
                }
                if properties.isSymbolicLink == true || properties.isPackage == true {
                    walk.skipDescendants()
                    continue
                }
                if properties.isDirectory == true {
                    var info = stat()
                    if lstat(file.path, &info) != 0 || info.st_dev != root.device
                        || info.st_flags & UInt32(SF_DATALESS) != 0 {
                        walk.skipDescendants()
                        skipped += 1
                    }
                    continue
                }
                if let item = candidate(file, category: category, device: root.device, now: now) {
                    matches += 1
                    items.append(item)
                    if items.count == previewLimit * 2 {
                        items = Array(items.sorted(by: order).prefix(previewLimit))
                    }
                }
            }
        }
        return Preview(items: Array(items.sorted(by: order).prefix(previewLimit)),
                       matches: matches, skippedLocations: skipped)
    }

    static func recheck(_ item: StorageItem, categories: Set<Category>) -> Bool {
        let path = item.path
        guard let category = categories.first(where: { path.hasPrefix($0.root + "/") }),
              let device = FileIdentity.at(StorageScanner.home)?.device,
              let current = candidate(item.url, category: category, device: device, now: Date()) else { return false }
        return current.identity == item.identity && current.bytes == item.bytes
    }

    private static func candidate(_ url: URL, category: Category, device: dev_t, now: Date) -> StorageItem? {
        if category == .reports {
            let extensions = ["ips", "crash", "spin", "diag", "dpsub"]
            guard extensions.contains(url.pathExtension.lowercased()) else { return nil }
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_dev == device, info.st_uid == getuid(),
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1, info.st_blocks > 0,
              info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else { return nil }
        let latest = max(info.st_mtimespec.tv_sec, info.st_atimespec.tv_sec, info.st_ctimespec.tv_sec)
        guard now.timeIntervalSince1970 - Double(latest) >= Double(category.days * 86_400) else { return nil }
        return StorageItem(path: url.path, bytes: Int64(info.st_blocks) * 512, identity: FileIdentity(info))
    }
}

struct CleanupPlan: Identifiable, Sendable {
    let id = UUID()
    let items: [StorageItem]
    let categories: Set<JunkCleanup.Category>

    init(_ items: [StorageItem], categories: Set<JunkCleanup.Category> = []) {
        var paths = Set<String>()
        let unique = items.filter { Cleanup.eligible($0) && paths.insert(Cleanup.userPath($0.path)).inserted }
        let directories = Set(unique.filter(\.isDirectory).map { Cleanup.userPath($0.path) })
        self.items = unique.filter { item in
            var parent = item.url.deletingLastPathComponent()
            while parent.path != "/" {
                if directories.contains(Cleanup.userPath(parent.path)) { return false }
                parent.deleteLastPathComponent()
            }
            return true
        }
        self.categories = categories
    }

    var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }

    func execute() -> (changes: [ScanCleanupChange], last: TrashedItem?, failed: Int, firstError: String?, history: [CleanupHistoryEntry]) {
        var changes: [ScanCleanupChange] = []
        var last: TrashedItem?
        var failed = 0
        var firstError: String?
        var history: [CleanupHistoryEntry] = []
        for item in items {
            do {
                if !categories.isEmpty, !JunkCleanup.recheck(item, categories: categories) {
                    throw CocoaError(.fileWriteInvalidFileName, userInfo: [
                        NSLocalizedDescriptionKey: "A cleanup candidate changed after the preview."
                    ])
                }
                last = try Cleanup.trash(item)
                changes.append(ScanCleanupChange(oldPath: item.path, destination: last?.url, item: item))
                history.append(CleanupHistoryEntry(item: item, trashURL: last?.url, failure: nil))
            } catch {
                failed += 1
                history.append(CleanupHistoryEntry(item: item, trashURL: nil, failure: error.localizedDescription))
                if firstError == nil { firstError = error.localizedDescription }
            }
        }
        return (changes, last, failed, firstError, history)
    }
}
