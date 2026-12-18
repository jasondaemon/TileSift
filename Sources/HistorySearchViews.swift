import SwiftUI
import AppKit

@MainActor
private final class DeepSearchModel: ObservableObject {
    @Published var pattern = ""
    @Published var minimum = "Any size"
    @Published var update: FileSearchUpdate?
    @Published var running = false
    @Published var error: String?
    private var task: Task<Void, Never>?

    static let sizes: [(String, Int64)] = [
        ("Any size", 0), ("10 MB or larger", 10_000_000), ("100 MB or larger", 100_000_000),
        ("1 GB or larger", 1_000_000_000), ("10 GB or larger", 10_000_000_000)
    ]

    func start(root: String) {
        stop()
        error = nil
        update = nil
        running = true
        let bytes = Self.sizes.first { $0.0 == minimum }?.1 ?? 0
        let query = FileSearchQuery(pattern: pattern, minimumBytes: bytes)
        task = Task {
            do {
                for try await partial in FileSearch.updates(root: root, query: query) {
                    guard !Task.isCancelled else { return }
                    update = partial
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            if !Task.isCancelled { running = false }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        running = false
    }
}

struct DeepSearchSheet: View {
    let root: String
    let openFolder: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = DeepSearchModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Search Files").font(.title2.weight(.semibold))
            Text(Cleanup.userPath(root)).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                TextField("File name or pattern, e.g. *.dmg", text: $model.pattern)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.start(root: root) }
                Picker("Minimum size", selection: $model.minimum) {
                    ForEach(DeepSearchModel.sizes.map(\.0), id: \.self) { Text($0) }
                }.labelsHidden()
                if model.running {
                    Button("Stop") { model.stop() }
                } else {
                    Button("Search") { model.start(root: root) }.keyboardShortcut(.defaultAction)
                }
            }
            if let error = model.error {
                Text(error).foregroundStyle(.secondary)
            }
            if let update = model.update {
                List(update.files) { file in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(file.name)
                            Text(Cleanup.userPath(file.url.deletingLastPathComponent().path))
                                .font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                        }
                        Spacer()
                        Text(formatBytes(file.bytes)).monospacedDigit()
                        Button("Open Folder") {
                            dismiss()
                            openFolder(file.url.deletingLastPathComponent().path)
                        }
                        Button("Reveal", systemImage: "arrow.up.forward.app") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Cleanup.userPath(file.path))])
                        }.labelStyle(.iconOnly).help("Reveal in Finder")
                    }
                }
                HStack {
                    Text(update.matches > update.files.count
                         ? "Showing \(update.files.count) largest of \(update.matches.formatted()) matches"
                         : "\(update.matches.formatted()) matches")
                    if update.unreadable > 0 { Text("· \(update.unreadable.formatted()) unreadable") }
                    if !model.running && !update.finished { Text("· Search stopped") }
                }.foregroundStyle(.secondary)
            } else {
                Spacer()
                if !model.running && model.error == nil {
                    Text("Search this folder and its subfolders by file name and on-disk size.").foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack {
                if model.running { ProgressView("Searching…").controlSize(.small) }
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
            }
        }
        .padding(22)
        .frame(width: 740, height: 520)
        .onDisappear { model.stop() }
    }
}

struct CleanupHistorySheet: View {
    @ObservedObject var history: CleanupHistory
    let moving: Bool
    let message: String?
    let restore: (TrashedItem) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cleanup History").font(.title2.weight(.semibold))
            if history.entries.isEmpty {
                ContentUnavailableView("No Cleanup History", systemImage: "clock")
            } else {
                List(history.entries) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.item.name)
                            Text(Cleanup.userPath(entry.item.path))
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            Text(entry.status.rawValue + " · " + entry.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                            if let failure = entry.failure {
                                Text(failure).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if let item = entry.trashedItem {
                            Button("Reveal in Trash") {
                                if FileIdentity.at(item.url.path) == item.original.identity {
                                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                                } else {
                                    NSWorkspace.shared.open(URL(fileURLWithPath: StorageScanner.home + "/.Trash"))
                                }
                            }
                            Button("Restore") { restore(item) }.disabled(moving)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            if let error = history.writeError {
                Text("Couldn’t save cleanup history. \(error)").foregroundStyle(.secondary)
            }
            HStack {
                if moving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
            }
        }
        .padding(22)
        .frame(width: 740, height: 520)
    }
}
