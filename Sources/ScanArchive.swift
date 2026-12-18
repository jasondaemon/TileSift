import Darwin

import Foundation

struct SavedScan: Codable, Sendable {
    let path: String
    let identity: FileIdentity
    let date: Date
    var result: ScanResult
}

@MainActor
final class ScanArchive {
    static let shared = ScanArchive()
    static let cleanupApplied = Notification.Name("TileSift.cleanupApplied")

    private static let limit = 12
    private static let maxBytes = 24 * 1024 * 1024
    private let file: URL
    private let writer = DispatchQueue(label: "TileSift.ScanArchive")
    var cleanupInProgress = false
    private var entries: [SavedScan]

    init(file: URL = ScanArchive.defaultFile) {
        self.file = file
        if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size <= Self.maxBytes,
           let data = try? Data(contentsOf: file),
           let saved = try? PropertyListDecoder().decode([SavedScan].self, from: data) {
            entries = Array(saved.suffix(Self.limit))
        } else {
            entries = []
        }
    }

    nonisolated private static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TileSift", isDirectory: true)
            .appendingPathComponent("ScanSnapshots-v1.plist")
    }

    func snapshot(for path: String) -> SavedScan? {
        entries.last { $0.path == path }
    }

    func comparison(for path: String) -> ScanComparison? {
        let scans = entries.filter { $0.path == path }.suffix(2)
        guard scans.count == 2, let previous = scans.first, let current = scans.last,
              previous.identity == current.identity else { return nil }
        return ScanComparison(previous: previous, current: current)
    }

    func preview(for path: String) -> SavedScan? {
        var seen = Set<String>()
        let ancestors = entries.reversed().filter {
            $0.path != path && ScanCleanupChange.contains($0.path, path) && seen.insert($0.path).inserted
        }
            .sorted { ScanCleanupChange.normalized($0.path).count > ScanCleanupChange.normalized($1.path).count }
        for entry in ancestors {
            if let preview = preview(for: path, in: entry.result, date: entry.date) { return preview }
        }
        return nil
    }

    func preview(for path: String, in result: ScanResult, date: Date) -> SavedScan? {
        let target = ScanCleanupChange.normalized(path)
        var items = result.folders
        while let item = items.first(where: { ScanCleanupChange.contains($0.path, target) }) {
            if ScanCleanupChange.normalized(item.path) == target {
                guard let identity = item.identity, item.isDirectory, !item.children.isEmpty else { return nil }
                let normalizedPrefix = ScanCleanupChange.normalized(item.path)
                func rebase(_ item: StorageItem) -> StorageItem {
                    let suffix = ScanCleanupChange.normalized(item.path).dropFirst(normalizedPrefix.count)
                    let destination = path + String(suffix)
                    if destination == item.path { return item }
                    return StorageItem(path: destination, bytes: item.bytes, identity: item.identity,
                                       children: item.children.map(rebase), createdAt: item.createdAt)
                }
                let scoped = ScanResult(folders: item.children.map(rebase),
                                        largest: result.largest.filter { ScanCleanupChange.contains(target, $0.path) }.map(rebase),
                                        review: result.review.filter { ScanCleanupChange.contains(target, $0.path) },
                                        bytes: item.bytes)
                return SavedScan(path: path, identity: identity, date: date, result: scoped)
            }
            items = item.children
        }
        return nil
    }

    func save(_ result: ScanResult, for path: String, identity: FileIdentity) {
        let last = snapshot(for: path)
        entries.removeAll { $0.path == path }
        if let last, last.identity == identity { entries.append(last) }
        entries.append(SavedScan(path: path, identity: identity, date: Date(), result: result))
        if entries.count > Self.limit {
            entries.remove(at: entries.firstIndex { $0.path != StorageScanner.dataVolume } ?? 0)
        }
        persist()
    }

    func discardSnapshot(for path: String) {
        guard entries.contains(where: { $0.path == path }) else { return }
        entries.removeAll { $0.path == path }
        persist()
    }

    func apply(_ changes: [ScanCleanupChange]) {
        guard !changes.isEmpty else { return }
        let latest = Dictionary(entries.indices.map { (entries[$0].path, $0) },
                                uniquingKeysWith: { _, newest in newest })
        let removedRoots = Set(entries.filter { entry in
            changes.contains { $0.affects(entry.path, device: entry.identity.device) && $0.removesRoot(entry.path) }
        }.map(\.path))
        entries = entries.enumerated().compactMap { index, entry in
            guard !removedRoots.contains(entry.path) else { return nil }
            guard latest[entry.path] == index else { return entry }
            var updated = entry
            for change in changes where change.affects(entry.path, device: entry.identity.device) {
                updated.result.apply(change, at: entry.path)
            }
            return updated
        }
        persist()
        NotificationCenter.default.post(name: Self.cleanupApplied, object: changes)
    }

    func flush() {
        writer.sync {}
    }

    private func persist() {
        let file = file
        let entries = entries
        let maximum = Self.maxBytes
        writer.async {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                var retained = entries
                var data = try encoder.encode(retained)
                while data.count > maximum && !retained.isEmpty {
                    retained.remove(at: retained.firstIndex { $0.path != StorageScanner.dataVolume } ?? 0)
                    data = try encoder.encode(retained)
                }
                try data.write(to: file, options: .atomic)
            } catch {
                // Scan results still work in memory if local storage is unavailable.
            }
        }
    }
}

struct ScanCleanupChange {
    let oldPath: String
    let destination: URL?
    let item: StorageItem

    func affects(_ root: String, device: dev_t?) -> Bool {
        guard let device, device == item.identity?.device else { return false }
        return Self.contains(root, oldPath) || removesRoot(root)
            || destination.map { Self.contains(root, $0.path) } == true
    }

    func removesRoot(_ root: String) -> Bool { Self.contains(oldPath, root) }

    static func contains(_ parent: String, _ child: String) -> Bool {
        let lhs = normalized(parent)
        let rhs = normalized(child)
        return lhs == "/" || lhs == rhs || rhs.hasPrefix(lhs + "/")
    }

    static func normalized(_ path: String) -> String {
        let data = StorageScanner.dataVolume
        if path == data { return "/" }
        return path.hasPrefix(data + "/") ? String(path.dropFirst(data.count)) : path
    }
}

extension ScanResult {
    mutating func apply(_ change: ScanCleanupChange, at root: String) {
        let source = ScanCleanupChange.normalized(change.oldPath)
        let destination = change.destination.map { ScanCleanupChange.normalized($0.path) }
        let scope = ScanCleanupChange.normalized(root)
        let remove = ScanCleanupChange.contains(scope, source)
        let insert = destination.map { ScanCleanupChange.contains(scope, $0) } == true
        let observed = Self.bytes(for: source, in: folders)
            ?? largest.first { ScanCleanupChange.normalized($0.path) == source }?.bytes
        let amount = remove ? (observed ?? change.item.bytes) : change.item.bytes

        if remove {
            folders = Self.adjust(folders, under: scope, at: source, delta: -amount, inserting: nil)
            largest.removeAll { ScanCleanupChange.contains(source, $0.path) }
        }
        if insert, let destination {
            let mappedPath = root.hasPrefix(StorageScanner.dataVolume)
                ? StorageScanner.dataVolume + destination : destination
            let added = StorageItem(path: mappedPath, bytes: amount, identity: change.item.identity, createdAt: change.item.createdAt)
            folders = Self.adjust(folders, under: scope, at: destination, delta: amount, inserting: added)
            if !added.isDirectory, amount >= 1_000_000 {
                largest.append(added)
                largest.sort(by: Self.larger)
                largest = Array(largest.prefix(40))
            }
        }
        bytes = max(folders.reduce(0) { $0 + $1.bytes }, bytes + (insert ? amount : 0) - (remove ? amount : 0))
        review.removeAll { folder in
            ScanCleanupChange.contains(folder.path, source) || ScanCleanupChange.contains(source, folder.path)
                || destination.map { ScanCleanupChange.contains(folder.path, $0) } == true
        }
    }

    private static func bytes(for path: String, in items: [StorageItem]) -> Int64? {
        guard let item = items.first(where: { ScanCleanupChange.contains($0.path, path) }) else { return nil }
        if ScanCleanupChange.normalized(item.path) == path { return item.bytes }
        return bytes(for: path, in: item.children)
    }

    private static func adjust(_ items: [StorageItem], under folder: String, at path: String,
                               delta: Int64, inserting added: StorageItem?) -> [StorageItem] {
        var updated = items.compactMap { item -> StorageItem? in
            let current = ScanCleanupChange.normalized(item.path)
            if current == path { return nil }
            guard ScanCleanupChange.contains(current, path) else { return item }
            let children = adjust(item.children, under: current, at: path, delta: delta, inserting: added)
            let bytes = max(children.reduce(0) { $0 + $1.bytes }, item.bytes + delta)
            return StorageItem(path: item.path, bytes: bytes, identity: item.identity, children: children, createdAt: item.createdAt)
        }
        if let added, URL(fileURLWithPath: path).deletingLastPathComponent().path == folder {
            updated.append(added)
        }
        return updated.sorted(by: larger)
    }

    private static func larger(_ lhs: StorageItem, _ rhs: StorageItem) -> Bool {
        lhs.bytes == rhs.bytes ? lhs.path < rhs.path : lhs.bytes > rhs.bytes
    }
}
