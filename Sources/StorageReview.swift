import Foundation

enum ReviewKind: String, Codable, Sendable {
    case downloads = "Downloads"
    case cache = "Cache data"
    case logs = "Log files"
    case backups = "Backups"
    case build = "Build data"
    case trash = "Trash"
    case large = "Large folder"

    var icon: String {
        switch self {
        case .downloads: "arrow.down.circle"
        case .cache: "tray"
        case .logs: "doc.text"
        case .backups: "externaldrive"
        case .build: "hammer"
        case .trash: "trash"
        case .large: "folder"
        }
    }

    // Names are discovery hints. A match grants no cleanup permission.
    static func hint(for name: String) -> Self? {
        switch name.lowercased() {
        case "downloads": .downloads
        case "cache", "caches", ".cache": .cache
        case "log", "logs": .logs
        case "backup", "backups", "archives": .backups
        case "deriveddata", "node_modules", ".build": .build
        case ".trash", ".trashes": .trash
        default: nil
        }
    }
}

struct ReviewFolder: Identifiable, Codable, Sendable {
    let path: String
    let bytes: Int64
    let kind: ReviewKind
    var id: String { path }
    var name: String { kind == .trash ? "Trash" : URL(fileURLWithPath: path).lastPathComponent }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.bytes == rhs.bytes ? lhs.path < rhs.path : lhs.bytes > rhs.bytes
    }
}

struct ReviewDiscovery {
    private struct FolderStart {
        let path: String
        let kind: ReviewKind
        let offset: Int64
    }

    private let root: String
    private let home: String
    private let dataVolume: String
    private let homeChildLevel: Int?
    private var active: [Int: FolderStart] = [:]
    private var hinted: [ReviewFolder] = []
    private var large: [ReviewFolder] = []

    init(root: String, home: String, dataVolume: String) {
        self.root = root
        self.home = home
        self.dataVolume = dataVolume
        let branches = [home, dataVolume + home]
        homeChildLevel = branches.compactMap { branch -> Int? in
            let prefix = root == "/" ? root : root + "/"
            if branch == root { return 1 }
            guard branch.hasPrefix(prefix) else { return nil }
            return branch.dropFirst(prefix.count).split(separator: "/").count + 1
        }.min()
    }

    mutating func enter(level: Int, name: String, path: () -> String, offset: Int64) {
        let hint = ReviewKind.hint(for: name)
        let shallow = homeChildLevel == level || (level == 1 && root != "/" && root != dataVolume)
        let possibleLibraryChild = homeChildLevel.map { level == $0 + 1 } ?? false
        guard hint != nil || shallow || possibleLibraryChild else { return }

        let original = path()
        let canonical = original.hasPrefix(dataVolume + home + "/")
            ? String(original.dropFirst(dataVolume.count)) : original
        // Review the current user's folders and folders on explicitly scanned volumes.
        if root == dataVolume || root == "/" {
            guard canonical.hasPrefix(home + "/") else { return }
        }
        let parts = canonical.split(separator: "/")
        guard !parts.dropLast().contains(where: { $0 == ".Trash" || $0 == ".Trashes" || $0.hasSuffix(".app") }) else { return }
        if hint == nil {
            let library = home + "/Library"
            let libraryChild = possibleLibraryChild && URL(fileURLWithPath: canonical).deletingLastPathComponent().path == library
            guard (shallow || libraryChild), canonical != home, canonical != library else { return }
        }
        active[level] = FolderStart(path: canonical, kind: hint ?? .large, offset: offset)
    }

    mutating func leave(level: Int, offset: Int64) {
        guard let folder = active.removeValue(forKey: level) else { return }
        let bytes = offset - folder.offset
        let minimum: Int64 = folder.kind == .large ? 1_000_000_000 : 64_000_000
        guard bytes >= minimum else { return }
        let candidate = ReviewFolder(path: folder.path, bytes: bytes, kind: folder.kind)
        if folder.kind == .large {
            Self.insert(candidate, into: &large)
        } else {
            Self.insert(candidate, into: &hinted)
        }
    }

    mutating func skip(level: Int) {
        active.removeValue(forKey: level)
    }

    var results: [ReviewFolder] {
        // Keep space for both size-based discoveries and recognizable cleanup locations.
        let targeted = Array(hinted.prefix(5))
        let general = Array(large.prefix(8 - targeted.count))
        let chosen = targeted + general
        let ids = Set(chosen.map(\.id))
        let extra = hinted.filter { !ids.contains($0.id) }.prefix(8 - chosen.count)
        return (chosen + extra).sorted(by: ReviewFolder.precedes)
    }

    private static func insert(_ candidate: ReviewFolder, into folders: inout [ReviewFolder]) {
        if folders.count == 12, let last = folders.last, !ReviewFolder.precedes(candidate, last) { return }
        folders.append(candidate)
        folders.sort(by: ReviewFolder.precedes)
        if folders.count > 12 { folders.removeLast() }
    }
}
