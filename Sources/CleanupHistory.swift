import Foundation
import Combine

struct CleanupHistoryEntry: Codable, Identifiable, Sendable {
    enum Status: String, Codable {
        case trashed = "Moved to Trash"
        case restored = "Restored"
        case skipped = "Skipped"
        case deleted = "Deleted"
    }

    let id: UUID
    let date: Date
    let item: StorageItem
    let trashURL: URL?
    var status: Status
    let failure: String?

    init(item: StorageItem, trashURL: URL?, failure: String?) {
        id = UUID()
        date = Date()
        self.item = StorageItem(path: item.path, bytes: item.bytes, identity: item.identity, createdAt: item.createdAt)
        self.trashURL = trashURL
        self.failure = failure
        status = failure == nil ? .trashed : .skipped
    }

    var trashedItem: TrashedItem? {
        guard status == .trashed, let trashURL else { return nil }
        return TrashedItem(original: item, url: trashURL)
    }
}

@MainActor
final class CleanupHistory: ObservableObject {
    static let shared = CleanupHistory()
    @Published private(set) var entries: [CleanupHistoryEntry] = []
    @Published private(set) var writeError: String?
    private let file: URL

    init(file: URL = CleanupHistory.defaultFile) {
        self.file = file
        if let data = try? Data(contentsOf: file),
           let decoded = try? PropertyListDecoder().decode([CleanupHistoryEntry].self, from: data) {
            entries = decoded
        }
    }

    nonisolated private static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TileSift/CleanupHistory.plist")
    }

    func record(_ batch: [CleanupHistoryEntry]) {
        entries = Array((Array(batch.reversed()) + entries).prefix(1000))
        save()
    }

    func mark(_ item: TrashedItem, as status: CleanupHistoryEntry.Status) {
        guard let index = entries.firstIndex(where: {
            $0.status == .trashed && $0.trashURL == item.url && $0.item.identity == item.original.identity
        }) else { return }
        entries[index].status = status
        save()
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(entries).write(to: file, options: .atomic)
            writeError = nil
        } catch {
            writeError = error.localizedDescription
        }
    }
}
