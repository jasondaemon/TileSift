import Foundation

struct ScanComparison {
    struct Growth: Identifiable {
        enum Kind: String { case grew = "Grew", new = "New", firstSeen = "First seen" }
        let item: StorageItem
        let bytes: Int64
        let kind: Kind
        var id: String { item.id }
    }

    let previous: Date
    let current: Date
    let growth: [Growth]
    let coverageChanged: Bool

    init(previous: SavedScan, current: SavedScan) {
        self.previous = previous.date
        self.current = current.date
        coverageChanged = previous.result.unreadable != current.result.unreadable
            || previous.result.mountPoints != current.result.mountPoints
            || previous.result.cloudPlaceholders != current.result.cloudPlaceholders
            || previous.result.coverage?.unreadable != current.result.coverage?.unreadable
            || previous.result.coverage?.mounts != current.result.coverage?.mounts

        func indexed(_ result: ScanResult) -> [String: StorageItem] {
            var paths: [String: StorageItem] = [:]
            func index(_ items: [StorageItem]) {
                for item in items where item.name != ".Trash" {
                    paths[item.path] = item
                    index(item.children)
                }
            }
            index(result.folders)
            index(result.largest.filter { !$0.path.contains("/.Trash/") })
            return paths
        }

        let before = indexed(previous.result)
        let after = indexed(current.result)
        let largestPaths = Set(current.result.largest.map(\.path))
        let changes: [Growth] = after.values.compactMap { item in
            guard let identity = item.identity, item.bytes > 0 else { return nil }
            if let old = before[item.path], identity == old.identity,
               item.createdAt == old.createdAt || old.createdAt == nil {
                return item.bytes > old.bytes
                    ? Growth(item: item, bytes: item.bytes - old.bytes, kind: .grew) : nil
            }
            // Retained scan trees are compact. Absence alone cannot establish that a file is new.
            if let created = item.createdAt, created > previous.date, created <= current.date {
                return Growth(item: item, bytes: item.bytes, kind: .new)
            }
            if largestPaths.contains(item.path) {
                return Growth(item: item, bytes: item.bytes, kind: .firstSeen)
            }
            return nil
        }
        func largest(_ kind: Growth.Kind) -> [Growth] {
            Array(changes.filter { $0.kind == kind }.sorted {
                $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
            }.prefix(40))
        }
        growth = largest(.grew) + largest(.new) + largest(.firstSeen)
    }
}
