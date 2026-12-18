import Darwin
import Foundation

struct FileSearchQuery: Sendable {
    let pattern: String
    let minimumBytes: Int64

    init(pattern: String, minimumBytes: Int64) {
        self.pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.minimumBytes = minimumBytes
    }

    func matches(_ name: String) -> Bool {
        let name = name.lowercased()
        if pattern.contains("*") || pattern.contains("?") {
            return fnmatch(pattern, name, 0) == 0
        }
        return pattern.isEmpty || name.contains(pattern)
    }
}

struct FileSearchUpdate: Sendable {
    let files: [StorageItem]
    let matches: Int
    var unreadable = 0
    var finished = false
}

enum FileSearch {
    static let limit = 250

    static func updates(root: String, query: FileSearchQuery) -> AsyncThrowingStream<FileSearchUpdate, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let worker = Task.detached(priority: .utility) {
                var files: [StorageItem] = []
                var count = 0
                var needsSort = false
                func results() -> [StorageItem] {
                    if needsSort {
                        files.sort { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }
                        files = Array(files.prefix(limit))
                        needsSort = false
                    }
                    return files
                }
                do {
                    let stats = try StorageScanner.scan(root, summaryProgress: { _, _ in
                        continuation.yield(FileSearchUpdate(files: results(), matches: count))
                    }, search: query, match: { item in
                        count += 1
                        files.append(item)
                        needsSort = true
                        if files.count == limit * 2 { _ = results() }
                    })
                    continuation.yield(FileSearchUpdate(files: results(), matches: count,
                                                        unreadable: stats.unreadable, finished: true))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }
}
