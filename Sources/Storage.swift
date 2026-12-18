import Darwin
import Foundation

struct FileIdentity: Equatable, Codable, Sendable {
    let device: dev_t
    let inode: ino_t
    let kind: mode_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        kind = info.st_mode & mode_t(S_IFMT)
    }

    static func at(_ path: String) -> Self? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Self(info)
    }
}

struct StorageItem: Identifiable, Codable, Sendable {
    let path: String
    let bytes: Int64
    let identity: FileIdentity?
    let children: [StorageItem]
    let nodeCount: Int
    let createdAt: Date?

    init(path: String, bytes: Int64, identity: FileIdentity?, children: [StorageItem] = [], createdAt: Date? = nil) {
        self.path = path
        self.bytes = bytes
        self.identity = identity
        self.children = children
        self.createdAt = createdAt
        nodeCount = 1 + children.reduce(0) { $0 + $1.nodeCount }
    }

    init(file path: String, bytes: Int64, info: stat) {
        let birth = info.st_birthtimespec
        let date = birth.tv_sec > 0
            ? Date(timeIntervalSince1970: Double(birth.tv_sec) + Double(birth.tv_nsec) / 1_000_000_000)
            : nil
        self.init(path: path, bytes: bytes, identity: FileIdentity(info), createdAt: date)
    }

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
    var name: String { url.lastPathComponent }
    var isDirectory: Bool { identity?.kind == mode_t(S_IFDIR) }
}

struct ScanCoverage: Codable, Sendable {
    var unreadable: [String] = []
    var mounts: [String] = []
}

struct ScanResult: Codable, Sendable {
    var folders: [StorageItem] = []
    var largest: [StorageItem] = []
    var review: [ReviewFolder] = []
    var bytes: Int64 = 0
    var visited = 0
    var unreadable = 0
    var mountPoints = 0
    var cloudPlaceholders = 0
    var protectedHomeFolders = 0
    var coverage: ScanCoverage?
}

enum StorageScanner {
    static let dataVolume = "/System/Volumes/Data"
    static let home = FileManager.default.homeDirectoryForCurrentUser.path

    static func scan(_ root: String, progress: ((ScanResult) -> Void)? = nil,
                     summaryProgress: ((Int64, Int) -> Void)? = nil,
                     search: FileSearchQuery? = nil, match: ((StorageItem) -> Void)? = nil) throws -> ScanResult {
        // Directory enumeration can trigger File Provider downloads. Keep
        // this synchronous walk on a thread that only measures local storage.
        let policyType = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previousPolicy = getiopolicy_np(policyType, IOPOL_SCOPE_THREAD)
        guard previousPolicy >= 0,
              setiopolicy_np(policyType, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = setiopolicy_np(policyType, IOPOL_SCOPE_THREAD, previousPolicy) }

        var rootInfo = stat()
        guard lstat(root, &rootInfo) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let rootIdentity = FileIdentity(rootInfo)
        guard rootIdentity.kind == mode_t(S_IFDIR) else { throw POSIXError(.ENOTDIR) }
        guard let argument = strdup(root) else { throw POSIXError(.ENOMEM) }
        defer { free(argument) }
        var paths: [UnsafeMutablePointer<CChar>?] = [argument, nil]
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { fts_close(tree) }

        var result = ScanResult()
        result.coverage = ScanCoverage()
        var review = ReviewDiscovery(root: root, home: home, dataVolume: dataVolume)
        var hardLinks = Set<Inode>()
        var hierarchy = ScanHierarchy()
        let clock = ContinuousClock()
        var nextUpdate = clock.now
        var iterations = 0

        func snapshot() -> ScanResult {
            var output = result
            output.folders = hierarchy.items(at: result.bytes)
            output.review = review.results
            return output
        }

        while true {
            if iterations.isMultiple(of: 256) {
                try Task.checkCancellation()
                if result.visited > 1, clock.now >= nextUpdate {
                    if let progress { progress(snapshot()) }
                    summaryProgress?(result.bytes, result.visited)
                    nextUpdate = clock.now + .milliseconds(650)
                }
            }
            iterations += 1
            errno = 0
            guard let pointer = fts_read(tree) else {
                if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                break
            }
            let entry = pointer.pointee
            let kind = Int32(entry.fts_info)
            let level = entry.fts_level
            if kind != FTS_DP { result.visited += 1 }

            func entryPath() -> String {
                FileManager.default.string(withFileSystemRepresentation: entry.fts_path,
                                           length: Int(entry.fts_pathlen))
            }

            if kind == FTS_DP {
                hierarchy.leave(level: level, offset: result.bytes)
                review.leave(level: Int(level), offset: result.bytes)
                continue
            }
            if kind == FTS_DNR || kind == FTS_ERR || kind == FTS_NS || kind == FTS_DC {
                if !hierarchy.leave(level: level, offset: result.bytes), level == 1 {
                    let identity = kind == FTS_NS || kind == FTS_ERR ? nil : entry.fts_statp.map { FileIdentity($0.pointee) }
                    hierarchy.add(StorageItem(path: entryPath(), bytes: 0, identity: identity))
                }
                review.skip(level: Int(level))
                if entry.fts_errno == EDEADLK {
                    result.cloudPlaceholders += 1
                } else if level == 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: entry.fts_errno) ?? .EACCES)
                } else {
                    result.unreadable += 1
                    if (result.coverage?.unreadable.count ?? 0) < 50 {
                        result.coverage?.unreadable.append(entryPath())
                    }
                    if entry.fts_errno == EACCES || entry.fts_errno == EPERM {
                        let path = entryPath()
                        if path.hasPrefix(home + "/") || path.hasPrefix(dataVolume + home + "/") {
                            result.protectedHomeFolders += 1
                        }
                    }
                }
                continue
            }
            guard let info = entry.fts_statp?.pointee else { continue }
            let onVolume = info.st_dev == rootIdentity.device
            if !onVolume {
                result.mountPoints += 1
                if (result.coverage?.mounts.count ?? 0) < 50 {
                    result.coverage?.mounts.append(entryPath())
                }
            }
            if let search {
                guard onVolume else { continue }
                if info.st_flags & UInt32(SF_DATALESS) != 0 {
                    result.cloudPlaceholders += 1
                    if kind == FTS_D, fts_set(tree, pointer, FTS_SKIP) != 0 {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    continue
                }
                let bytes = max(0, info.st_blocks) * 512
                if kind == FTS_F, bytes >= search.minimumBytes, let path = entry.fts_path,
                   let name = strrchr(path, Int32(UInt8(ascii: "/")))?.advanced(by: 1),
                   search.matches(String(cString: name)) {
                    match?(StorageItem(file: entryPath(), bytes: bytes, info: info))
                }
                continue
            }
            let duplicate = onVolume && info.st_mode & mode_t(S_IFMT) != mode_t(S_IFDIR)
                && info.st_nlink > 1 && !hardLinks.insert(Inode(device: info.st_dev, inode: info.st_ino)).inserted
            let bytes = onVolume && !duplicate ? max(0, info.st_blocks) * 512 : 0
            result.bytes += bytes

            if level > 0 {
                if kind == FTS_D && onVolume {
                    hierarchy.enter(path: entryPath(), level: level, identity: FileIdentity(info),
                                    offset: result.bytes - bytes)
                } else if level == 1 || hierarchy.wants(bytes) {
                    let path = entryPath()
                    hierarchy.add(kind == FTS_F ? StorageItem(file: path, bytes: bytes, info: info)
                        : StorageItem(path: path, bytes: bytes, identity: FileIdentity(info)))
                }
            }
            guard onVolume, !duplicate else { continue }
            if info.st_flags & UInt32(SF_DATALESS) != 0 {
                result.cloudPlaceholders += 1
                if kind == FTS_D, fts_set(tree, pointer, FTS_SKIP) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                continue
            }

            if kind == FTS_D, level > 0, let path = entry.fts_path {
                let nameStart = strrchr(path, Int32(UInt8(ascii: "/")))?.advanced(by: 1) ?? path
                let name = String(cString: nameStart)
                review.enter(level: Int(level), name: name, path: {
                    FileManager.default.string(withFileSystemRepresentation: entry.fts_path,
                                               length: Int(entry.fts_pathlen))
                }, offset: result.bytes - bytes)
            }
            if kind == FTS_F, bytes >= 1_000_000,
               result.largest.count < 40 || bytes > (result.largest.last?.bytes ?? 0) {
                let item = StorageItem(file: entryPath(), bytes: bytes, info: info)
                let index = result.largest.firstIndex { $0.bytes < bytes } ?? result.largest.endIndex
                result.largest.insert(item, at: index)
                if result.largest.count > 40 { result.largest.removeLast() }
            }
        }
        try Task.checkCancellation()
        return snapshot()
    }

    private struct Inode: Hashable {
        let device: dev_t
        let inode: ino_t
    }
}

private struct ScanHierarchy {
    private struct Branch {
        let path: String
        let level: Int16
        let identity: FileIdentity?
        let offset: Int64
        var children: [StorageItem] = []
    }

    private var active: [Branch] = []
    private var roots: [StorageItem] = []

    private static let childLimit = 24
    private static let subtreeBudget = 384

    mutating func enter(path: String, level: Int16, identity: FileIdentity, offset: Int64) {
        active.append(Branch(path: path, level: level, identity: identity, offset: offset))
    }

    @discardableResult
    mutating func leave(level: Int16, offset: Int64) -> Bool {
        guard let branch = active.last, branch.level == level else { return false }
        active.removeLast()
        let children = Self.trim(branch.children, to: Self.subtreeBudget - 1)
        add(StorageItem(path: branch.path, bytes: offset - branch.offset,
                        identity: branch.identity, children: children))
        return true
    }

    func wants(_ bytes: Int64) -> Bool {
        guard bytes > 0, let siblings = active.last?.children else { return false }
        return siblings.count < Self.childLimit || bytes >= (siblings.last?.bytes ?? 0)
    }

    mutating func add(_ item: StorageItem) {
        guard let parent = active.indices.last else {
            roots.append(item)
            return
        }
        guard wants(item.bytes) else { return }
        let siblings = active[parent].children
        if siblings.count == Self.childLimit, let last = siblings.last, !Self.larger(item, last) { return }
        let position = siblings.firstIndex { Self.larger(item, $0) } ?? siblings.endIndex
        active[parent].children.insert(item, at: position)
        if active[parent].children.count > Self.childLimit { active[parent].children.removeLast() }
    }

    func items(at offset: Int64) -> [StorageItem] {
        var copy = self
        while let branch = copy.active.last { copy.leave(level: branch.level, offset: offset) }
        return copy.roots.sorted(by: Self.larger)
    }

    // Cap retained detail per subtree without imposing a depth limit. Allocate
    // space for direct children first, then favor heavier branches.
    private static func trim(_ items: [StorageItem], to limit: Int) -> [StorageItem] {
        guard limit > 0 else { return [] }
        guard items.reduce(0, { $0 + $1.nodeCount }) > limit else { return items }
        let kept = Array(items.prefix(limit))
        var budgets = Array(repeating: 1, count: kept.count)
        var remaining = limit - kept.count
        var weight = kept.reduce(0.0) { $0 + ($1.children.isEmpty ? 0 : Double($1.bytes)) }
        for (index, item) in kept.enumerated() where !item.children.isEmpty {
            let share = weight > 0 ? Double(item.bytes) / weight : 0
            let extra = min(remaining, item.nodeCount - 1, Int((Double(remaining) * share).rounded(.up)))
            budgets[index] += extra
            remaining -= extra
            weight -= Double(item.bytes)
        }
        return zip(kept, budgets).map { item, budget in
            guard item.nodeCount > budget else { return item }
            return StorageItem(path: item.path, bytes: item.bytes, identity: item.identity,
                               children: trim(item.children, to: budget - 1))
        }
    }

    private static func larger(_ lhs: StorageItem, _ rhs: StorageItem) -> Bool {
        lhs.bytes == rhs.bytes ? lhs.path < rhs.path : lhs.bytes > rhs.bytes
    }
}

struct VolumeSpace {
    let capacity: Int64
    let available: Int64
    let used: Int64
    let mountPath: String

    init?(_ path: String) {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        let blockSize = Int64(info.f_bsize)
        capacity = Int64(info.f_blocks) * blockSize
        available = Int64(info.f_bavail) * blockSize
        used = Int64(info.f_blocks - info.f_bfree) * blockSize
        mountPath = withUnsafeBytes(of: &info.f_mntonname) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

func formatBytes(_ value: Int64) -> String {
    if value == 0 { return "0 bytes" }
    return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
}
