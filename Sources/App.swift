import AppKit
import Carbon
import Darwin
import SwiftUI

struct TileSiftApp: App {
    @NSApplicationDelegateAdaptor(TileSiftAppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup("TileSift") {
            DriveView()
                .frame(minWidth: 880, minHeight: 580)
        }
        .defaultSize(width: 1080, height: 730)
    }
}

private final class TileSiftAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        ScanArchive.shared.flush()
    }
}

private struct ScanLocation: Identifiable {
    let title: String
    let id: String
    let icon: String
}

private enum CleanupConfirmation {
    case trash(StorageItem)
    case delete(TrashedItem)

    var title: String {
        switch self {
        case .trash: "Move to Trash?"
        case .delete: "Permanently delete from Trash?"
        }
    }
}

@MainActor
private enum DiskAccessSetup {
    enum Pane: String {
        case fullDiskAccess = "Privacy_AllFiles"
        case filesAndFolders = "Privacy_FilesAndFolders"
    }

    static func canReadProtectedFolders() -> Bool {
        // macOS does not expose a Full Disk Access status API. Probe access
        // to local protected directories without opening any files inside.
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        var checked = false
        for name in ["Mail", "Safari"] {
            let path = library.appendingPathComponent(name).path
            guard let directory = opendir(path) else {
                if errno == ENOENT || errno == ENOTDIR { continue }
                return false
            }
            errno = 0
            let entry = readdir(directory)
            let canList = entry != nil || errno == 0
            closedir(directory)
            guard canList else { return false }
            checked = true
        }
        return checked
    }

    static func openSettings(_ pane: Pane = .fullDiskAccess) {
        let workspace = NSWorkspace.shared
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)"),
           workspace.open(url) {
            return
        }
        if let settings = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            workspace.open(settings)
        }
    }
}

@MainActor
private final class DriveModel: ObservableObject {
    @Published var showDiskAccessSetup = !DiskAccessSetup.canReadProtectedFolders()
    @Published var tab = "Map"
    @Published var search = ""
    @Published var groupedItems: TreemapGroup?
    @Published var showScanDetails = false
    @Published var selection: String?
    @Published var confirmation: CleanupConfirmation?
    @Published var root = StorageScanner.dataVolume
    @Published var result: ScanResult?
    @Published var review: [ReviewFolder] = []
    @Published private(set) var reviewScope = StorageScanner.dataVolume
    @Published var space: VolumeSpace?
    @Published private(set) var estimate: Int64?
    @Published private(set) var savedScanDate: Date?
    let progress = ScanProgress()
    @Published private(set) var partial = false
    @Published private(set) var running = false
    @Published private(set) var backgroundCount = 0
    @Published var message: String?
    @Published var moved: String?
    @Published var lastTrashed: TrashedItem?
    @Published var moving = false
    private struct ScanOutput {
        let result: ScanResult
        let identity: FileIdentity
        let space: VolumeSpace?
    }

    private struct ActiveScan {
        let path: String
        let id: UUID
        let task: Task<ScanOutput, Error>
        let estimate: Int64?
        var identity: FileIdentity?
        var baseline: SavedScan?
        var snapshot: ScanResult?
        var visited = 0
        var bytes: Int64 = 0
        var updated = Date()
    }

    private var activeScans: [ActiveScan] = []
    private let archive = ScanArchive.shared
    private var refreshedPaths = Set<String>()
    private var volumeByPath: [String: VolumeSpace] = [:]

    func scan(_ path: String, reuse: Bool = false, reviewFromHere: Bool = false) {
        guard !moving else { return }
        if reviewFromHere && path != reviewScope {
            reviewScope = path
            review = []
        }
        let previous = root
        root = path
        if let known = volumeByPath[path] {
            space = known
        } else if !ScanCleanupChange.contains(previous, path) && !ScanCleanupChange.contains(path, previous) {
            space = nil
        }
        selection = nil
        message = nil

        if reuse, let active = activeScans.first(where: { $0.path == path }) {
            result = active.baseline?.result ?? active.snapshot
            savedScanDate = active.baseline?.date
            progress.update(active.bytes, at: active.updated)
            estimate = active.estimate
            partial = true
            updateScanStatus()
            return
        }
        let saved = archive.snapshot(for: path)
        if reuse, refreshedPaths.contains(path), let cached = saved {
            estimate = cached.result.bytes
            apply(cached.result, for: path)
            updateScanStatus()
            return
        }

        let baseline = saved ?? archive.preview(for: path)
        estimate = baseline?.result.bytes
        cancelScan(for: path)
        // Keep the wider review scan available as the user drills into folders.
        if activeScans.count >= 2 {
            let candidate = activeScans.first { $0.path != reviewScope } ?? activeScans[0]
            cancelScan(for: candidate.path)
        }
        result = baseline?.result
        savedScanDate = baseline?.date
        progress.update(0)
        if path == reviewScope, let baseline { review = baseline.result.review }
        partial = true
        let id = UUID()
        let hasPreview = baseline != nil
        let task = Task.detached(priority: hasPreview ? .utility : .userInitiated) { [weak self] in
            if hasPreview { try await Task.sleep(for: .milliseconds(180)) }
            try Task.checkCancellation()
            guard let identity = FileIdentity.at(path) else { throw CocoaError(.fileReadNoSuchFile) }
            let space = VolumeSpace(path)
            await self?.receiveMetadata(identity: identity, space: space, for: path, id: id)
            let output: ScanResult
            if hasPreview {
                output = try StorageScanner.scan(path, summaryProgress: { bytes, visited in
                    Task { @MainActor [weak self] in
                        self?.publish(bytes: bytes, visited: visited, snapshot: nil, for: path, id: id)
                    }
                })
            } else {
                output = try StorageScanner.scan(path, progress: { snapshot in
                    Task { @MainActor [weak self] in
                        self?.publish(bytes: snapshot.bytes, visited: snapshot.visited, snapshot: snapshot, for: path, id: id)
                    }
                })
            }
            guard FileIdentity.at(path) == identity else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [
                    NSLocalizedDescriptionKey: "The folder changed during the scan. Scan it again to refresh the map."
                ])
            }
            return ScanOutput(result: output, identity: identity, space: VolumeSpace(path))
        }
        activeScans.append(ActiveScan(path: path, id: id, task: task, estimate: estimate,
                                      identity: baseline?.identity, baseline: baseline))
        updateScanStatus()
        Task(priority: hasPreview ? .utility : .userInitiated) {
            let outcome = await task.result
            guard activeScans.contains(where: { $0.id == id }) else { return }
            activeScans.removeAll { $0.id == id }
            updateScanStatus()
            switch outcome {
            case .success(let output):
                archive.save(output.result, for: path, identity: output.identity)
                refreshedPaths.insert(path)
                volumeByPath[path] = output.space
                apply(output.result, for: path)
                if root == path { space = output.space }
            case .failure(let error):
                if root == path {
                    partial = result != nil
                    message = error.localizedDescription
                }
            }
        }
    }

    private func receiveMetadata(identity: FileIdentity, space: VolumeSpace?, for path: String, id: UUID) {
        guard let index = activeScans.firstIndex(where: { $0.id == id }) else { return }
        activeScans[index].identity = identity
        if let baseline = activeScans[index].baseline, baseline.identity != identity {
            activeScans[index].baseline = nil
            refreshedPaths.remove(path)
            archive.discardSnapshot(for: path)
            if path == root {
                result = nil
                savedScanDate = nil
            }
            if path == reviewScope { review = [] }
        }
        volumeByPath[path] = space
        if path == root { self.space = space }
    }

    private func publish(bytes: Int64, visited: Int, snapshot: ScanResult?, for path: String, id: UUID) {
        guard let index = activeScans.firstIndex(where: { $0.id == id }),
              visited > activeScans[index].visited else { return }
        let updated = Date()
        activeScans[index].visited = visited
        activeScans[index].bytes = bytes
        activeScans[index].snapshot = snapshot
        activeScans[index].updated = updated
        if path == root {
            progress.update(bytes, at: updated)
            if let snapshot { result = snapshot }
        }
        if path == reviewScope, let snapshot { review = snapshot.review }
    }

    private func apply(_ output: ScanResult, for path: String) {
        if path == root {
            result = output
            savedScanDate = nil
            progress.update(output.bytes)
            partial = false
        }
        if path == reviewScope { review = output.review }
    }

    private func updateScanStatus() {
        running = activeScans.contains { $0.path == root }
        backgroundCount = activeScans.count - (running ? 1 : 0)
    }

    private func cancelScan(for path: String) {
        guard let index = activeScans.firstIndex(where: { $0.path == path }) else { return }
        activeScans.remove(at: index).task.cancel()
    }

    func refreshAfterCleanup(_ change: ScanCleanupChange) {
        // A walk already in progress may have counted the item before it
        // moved. Discard affected walks so they cannot overwrite the update.
        let affected = activeScans.filter { change.affects($0.path, device: $0.identity?.device) }
        for scan in affected { cancelScan(for: scan.path) }
        updateScanStatus()

        if change.removesRoot(root) {
            scan(URL(fileURLWithPath: change.oldPath).deletingLastPathComponent().path, reuse: true)
            return
        }
        if change.affects(root, device: FileIdentity.at(root)?.device) {
            if let saved = archive.snapshot(for: root) {
                result = saved.result
                if partial { savedScanDate = saved.date }
                partial = false
                refreshedPaths.insert(root)
            } else {
                result?.apply(change, at: root)
            }
            progress.update(result?.bytes ?? 0)
            if let selection, ScanCleanupChange.contains(change.oldPath, selection) { self.selection = nil }
        }
        space = VolumeSpace(root)
        if let saved = archive.snapshot(for: reviewScope) {
            review = saved.result.review
        } else if change.affects(reviewScope, device: FileIdentity.at(reviewScope)?.device) {
            review.removeAll { folder in
                ScanCleanupChange.contains(folder.path, change.oldPath)
                    || ScanCleanupChange.contains(change.oldPath, folder.path)
                    || change.destination.map { ScanCleanupChange.contains(folder.path, $0.path) } == true
            }
        }
    }

    func stop() {
        cancelScan(for: root)
        updateScanStatus()
    }

    func stopAll() {
        for scan in activeScans { scan.task.cancel() }
        activeScans.removeAll()
        updateScanStatus()
    }

    func trash(_ item: StorageItem) {
        guard !moving else { return }
        moving = true
        Task {
            do {
                lastTrashed = try await Task.detached(priority: .userInitiated) { try Cleanup.trash(item) }.value
                moving = false
                moved = "Moved “\(item.name)” to Trash."
                archive.apply(ScanCleanupChange(oldPath: item.path, destination: lastTrashed?.url, item: item))
            } catch {
                moving = false
                message = error.localizedDescription
            }
        }
    }
    func permanentlyDelete(_ item: TrashedItem) {
        guard !moving else { return }
        moving = true
        message = nil
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try Cleanup.deleteFromTrash(item) }.value
                lastTrashed = nil
                moved = "Permanently deleted “\(item.original.name)”."
                moving = false
                archive.apply(ScanCleanupChange(oldPath: item.url.path, destination: nil, item: item.original))
            } catch {
                moving = false
                message = error.localizedDescription
            }
        }
    }

}

private struct DriveView: View {
    @StateObject private var model = DriveModel()

    private var locations: [ScanLocation] {
        [
            ScanLocation(title: "Startup Data", id: StorageScanner.dataVolume, icon: "internaldrive"),
            ScanLocation(title: "Home Folder", id: StorageScanner.home, icon: "house")
        ]
    }

    private var items: [StorageItem] {
        guard let result = model.result else { return [] }
        let all = model.tab == "Largest" ? result.largest : result.folders
        let excluded = model.tab == "Folders" ? model.groupedItems?.displayedPaths : nil
        guard !model.search.isEmpty || excluded != nil else { return all }
        return all.filter { item in
            excluded?.contains(item.path) != true
                && (model.search.isEmpty || item.path.localizedStandardContains(model.search))
        }
    }

    private var selected: StorageItem? {
        guard let id = model.selection else { return nil }
        var level = items
        while let item = level.first(where: { $0.id == id || id.hasPrefix($0.path + "/") }) {
            if item.id == id { return item }
            level = item.children
        }
        return nil
    }

    private var canShowDriveCapacity: Bool {
        guard let space = model.space, space.capacity > 0 else { return false }
        return model.root == StorageScanner.dataVolume || model.root == space.mountPath
    }

    private func driveMapSpace(measured: Int64) -> DriveMapSpace? {
        guard canShowDriveCapacity, let space = model.space else { return nil }
        return DriveMapSpace(capacity: space.capacity, available: space.available, measured: measured)
    }

    var body: some View {
        Group {
            if model.showDiskAccessSetup {
                diskAccessSetup
            } else {
                driveContent
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.showDiskAccessSetup, DiskAccessSetup.canReadProtectedFolders() {
                model.showDiskAccessSetup = false
            }
        }
    }

    private var diskAccessSetup: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "internaldrive.fill")
                .font(.system(size: 42))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Set up disk access").font(.largeTitle.weight(.semibold))
            Text("TileSift couldn’t verify access to protected folders. Enable Full Disk Access for the broadest scan, or choose individual permissions under Files & Folders.")
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("In System Settings, add or enable TileSift.app under Privacy & Security. If macOS offers Quit & Reopen, choose it to apply the change.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Open Full Disk Access", systemImage: "arrow.up.right.square") {
                    DiskAccessSetup.openSettings()
                }
                .buttonStyle(.borderedProminent)
                Button("Continue with Current Access") {
                    model.showDiskAccessSetup = false
                }
            }
            .controlSize(.large)
            Button("Open Files & Folders") {
                DiskAccessSetup.openSettings(.filesAndFolders)
            }
            .buttonStyle(.link)
        }
        .frame(maxWidth: 520, alignment: .leading)
        .padding(36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var driveContent: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                header
                Divider()
                scanBody
                Divider()
                actionBar
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .task { if model.result == nil && !model.running { navigate(StorageScanner.dataVolume) } }
        .onDisappear { model.stopAll() }
        .onReceive(NotificationCenter.default.publisher(for: ScanArchive.cleanupApplied)) { notification in
            if let change = notification.object as? ScanCleanupChange { model.refreshAfterCleanup(change) }
        }
        .alert(model.confirmation?.title ?? "", isPresented: Binding(
            get: { model.confirmation != nil },
            set: { if !$0 { model.confirmation = nil } }
        ), presenting: model.confirmation) { confirmation in
            Button("Cancel", role: .cancel) {}
            switch confirmation {
            case .trash(let item):
                Button("Move to Trash", role: .destructive) { model.trash(item) }
            case .delete(let item):
                Button("Delete Permanently", role: .destructive) { model.permanentlyDelete(item) }
            }
        } message: { confirmation in
            switch confirmation {
            case .trash(let item):
                Text("\(Cleanup.userPath(item.path))\n\n\(formatBytes(item.bytes)) measured on disk. Space is released when the item is deleted from Trash.")
            case .delete(let item):
                Text("“\(item.original.name)” will be deleted from Trash. This cannot be undone.")
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("TileSift", systemImage: "internaldrive.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
            VStack(alignment: .leading, spacing: 4) {
                sidebarHeading("Locations")
                ForEach(locations) { location in
                    sidebarButton(location.title, path: location.id, icon: location.icon)
                }
                Button { chooseFolder() } label: {
                    Label("Choose Folder…", systemImage: "folder.badge.plus").padding(8)
                }
                .buttonStyle(.plain)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    sidebarHeading("Review for Cleanup")
                    Spacer()
                    Button {
                        navigate(model.reviewScope, reuse: false)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Refresh cleanup suggestions")
                    .help("Rescan the location used to find cleanup suggestions")
                    .disabled(model.running && model.root == model.reviewScope)
                }
                if model.review.isEmpty {
                    Text(model.running && model.root == model.reviewScope
                         ? "Finding folders to review…" : "No suggestions from this scan.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(model.review) { folder in
                            reviewButton(folder)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
            VStack(alignment: .leading, spacing: 11) {
                Button("Full Disk Access", systemImage: "lock.shield") {
                    DiskAccessSetup.openSettings()
                }
                .help("Open System Settings to manage Full Disk Access")
                Button("Open Finder Trash", systemImage: "arrow.up.forward.app") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: StorageScanner.home + "/.Trash", isDirectory: true))
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(8)
        }
        .padding(16)
        .frame(width: 232)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
        .disabled(model.moving)
    }

    private func sidebarHeading(_ label: String) -> some View {
        Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 8)
    }

    private func sidebarButton(_ label: String, path: String, icon: String) -> some View {
        Button { navigate(path, reviewFromHere: true) } label: {
            Label(label, systemImage: icon)
                .padding(.horizontal, 8).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(model.root == path ? Color.accentColor.opacity(0.16) : .clear,
                            in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func reviewButton(_ folder: ReviewFolder) -> some View {
        Button { navigate(folder.path) } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: folder.kind.icon)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name).lineLimit(1).truncationMode(.middle)
                    Text(folder.kind.rawValue == folder.name
                         ? formatBytes(folder.bytes)
                         : "\(formatBytes(folder.bytes)) · \(folder.kind.rawValue)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(model.root == folder.path ? Color.accentColor.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(folder.path)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(locations.first { $0.id == model.root }?.title ??
                         URL(fileURLWithPath: model.root).lastPathComponent)
                        .font(.largeTitle.weight(.semibold))
                    HStack(spacing: 8) {
                        breadcrumb
                        if model.result != nil || model.running {
                            Divider().frame(height: 10)
                            scanSummary
                        }
                    }
                    if model.backgroundCount > 0 {
                        Text(model.backgroundCount == 1 ? "1 scan in background" : "\(model.backgroundCount) scans in background")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Up", systemImage: "arrow.up") {
                    navigate(URL(fileURLWithPath: model.root).deletingLastPathComponent().path)
                }
                .disabled(model.root == "/" || model.root == StorageScanner.dataVolume || model.moving)
                if model.running {
                    Button("Stop") { model.stop() }
                } else {
                    Button("Scan Again", systemImage: "arrow.clockwise") { navigate(model.root, reuse: false) }
                        .disabled(model.moving)
                }
            }
            if let space = model.space, space.capacity > 0 {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("\(formatBytes(space.available)) available").fontWeight(.semibold)
                        Spacer()
                        Text("\(formatBytes(space.used)) occupied · \(formatBytes(space.capacity)) capacity")
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    storageBar(space)
                }
            }
        }
        .padding(22)
    }

    private var scanSummary: some View {
        HStack(spacing: 5) {
            ScanStatus(stage: scanStage)
            if model.savedScanDate != nil {
                Text("· Saved map")
            }
            let needsAccess = !model.running && (model.result?.protectedHomeFolders ?? 0) > 0
            Button { model.showScanDetails.toggle() } label: {
                Image(systemName: needsAccess ? "exclamationmark.circle" : "info.circle")
                    .foregroundStyle(needsAccess ? Color.orange : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Scan Details")
            .accessibilityLabel("Scan Details")
            .popover(isPresented: $model.showScanDetails, arrowEdge: .bottom) {
                scanDetails
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var scanDetails: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Scan Details").font(.headline)
            if let saved = model.savedScanDate {
                LabeledContent("Saved map") { Text(saved, format: .dateTime.month().day().hour().minute()) }
            }
            if model.running {
                CurrentScanMeasurement(progress: model.progress)
            }
            if let result = model.result {
                LabeledContent("Measured file allocations", value: formatBytes(result.bytes))
                LabeledContent("Entries scanned", value: result.visited.formatted())
                if result.unreadable > 0 {
                    LabeledContent("Unreadable entries", value: result.unreadable.formatted())
                }
                if result.mountPoints > 0 {
                    LabeledContent("Mount points skipped", value: result.mountPoints.formatted())
                }
                if result.cloudPlaceholders > 0 {
                    LabeledContent("Cloud placeholders", value: result.cloudPlaceholders.formatted())
                }
                if let drive = driveMapSpace(measured: result.bytes) {
                    Divider()
                    LabeledContent("Free space", value: formatBytes(drive.free))
                    if drive.unscanned > 0 {
                        LabeledContent(scanStage.isComplete || model.savedScanDate != nil
                                       ? "Accounting difference" : "Unscanned space", value: formatBytes(drive.unscanned))
                    }
                    if drive.measuredScale < 1 {
                        Text("Measured tiles are scaled to fit reported occupancy.")
                            .foregroundStyle(.secondary)
                    } else if drive.unscanned > 0 {
                        Text("Reported occupancy minus measured file allocations. Other volumes, filesystem overhead, and shared blocks can affect the comparison.")
                            .foregroundStyle(.secondary)
                    }
                }
                if model.tab == "Map" {
                    let emptyCount = items.lazy.filter { $0.bytes == 0 }.count
                    if emptyCount > 0 {
                        Button("Show \(emptyCount.formatted()) entries without measured space in List") {
                            model.tab = "Folders"
                            model.showScanDetails = false
                        }
                        .buttonStyle(.link)
                    }
                }
                if !model.running, result.protectedHomeFolders > 0 {
                    Button("Review access to protected folders") {
                        DiskAccessSetup.openSettings(.filesAndFolders)
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .font(.callout)
        .padding(16)
        .frame(width: 340)
    }

    private func storageBar(_ space: VolumeSpace) -> some View {
        ScanCapacityBar(progress: model.progress, space: space, estimate: model.estimate,
                        complete: model.result != nil && !model.partial && !model.running, running: model.running)
    }

    private var breadcrumbs: [ScanLocation] {
        let root = model.root
        let base = locations.first { root == $0.id || root.hasPrefix($0.id + "/") }
            ?? ScanLocation(title: "Disk", id: "/", icon: "internaldrive")
        var trail = [base]
        var path = base.id
        for name in root.dropFirst(path.count).split(separator: "/") {
            path = URL(fileURLWithPath: path).appendingPathComponent(String(name)).path
            trail.append(ScanLocation(title: String(name), id: path, icon: "folder"))
        }
        return trail
    }

    private var breadcrumb: some View {
        let trail = breadcrumbs
        return HStack(spacing: 6) {
            if trail.count > 4 {
                Menu {
                    ForEach(trail.dropLast(3)) { crumb in
                        Button(crumb.title) { navigate(crumb.id) }
                    }
                } label: {
                    Image(systemName: "ellipsis").accessibilityLabel("Parent folders")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            ForEach(trail.suffix(trail.count > 4 ? 3 : 4)) { crumb in
                if crumb.id != trail.first?.id {
                    Image(systemName: "chevron.right").font(.caption2)
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                if crumb.id == model.root {
                    Text(crumb.title).lineLimit(1)
                } else {
                    Button { navigate(crumb.id) } label: {
                        Text(crumb.title).lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .disabled(model.moving)
        .help(model.root)
    }

    @ViewBuilder
    private var scanBody: some View {
        if model.running && model.result == nil && !(canShowDriveCapacity && model.tab == "Map") {
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text("Scanning storage").font(.headline)
                ScanStatus(stage: scanStage).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let result = model.result ?? (canShowDriveCapacity && model.tab == "Map" ? ScanResult() : nil) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Picker("View", selection: $model.tab) {
                        Text("Map").tag("Map")
                        Text("List").tag("Folders")
                        Text("Largest Files").tag("Largest")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 250)
                    Spacer()
                    if model.tab == "Folders", model.groupedItems != nil {
                        Text("Grouped items").font(.callout).foregroundStyle(.secondary)
                        Button("Show All") { model.groupedItems = nil }
                    }
                    TextField("Filter results", text: $model.search)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 190)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
                if model.tab == "Map" {
                    StorageTreemap(items: items, drive: driveMapSpace(measured: result.bytes),
                                   capacity: model.space?.capacity, measured: result.bytes, selection: model.selection,
                                   select: { model.selection = $0.id }, open: open, reveal: reveal, getInfo: getInfo,
                                   trash: { model.confirmation = .trash($0) },
                                   showList: { model.tab = "Folders"; model.groupedItems = nil },
                                   openGroup: openGroup, moving: model.moving, scanStage: scanStage,
                                   usesSavedSnapshot: model.savedScanDate != nil)
                } else {
                    itemTable
                }

            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: model.message == nil ? "internaldrive" : "exclamationmark.triangle")
                    .font(.largeTitle).foregroundStyle(.secondary)
                Text(model.message ?? "Scan stopped").font(.headline)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var scanStage: ScanStage {
        if model.running { return .scanning(model.progress) }
        return model.partial || model.result == nil ? .partial : .complete
    }

    private var itemTable: some View {
        Table(items, selection: $model.selection) {
            TableColumn("Name") { item in
                Label(item.name, systemImage: item.isDirectory ? "folder.fill" : "doc")
                    .foregroundStyle(.primary)
                    .help(item.path)
            }
            TableColumn("On Disk") { item in
                Text(formatBytes(item.bytes)).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 92, ideal: 106, max: 145)
            TableColumn("Location") { item in
                Text(item.url.deletingLastPathComponent().path)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let item = items.first(where: { ids.contains($0.id) }) {
                StorageItemMenu(item: item, moving: model.moving, open: open, reveal: reveal,
                                getInfo: getInfo, trash: { model.confirmation = .trash($0) })
            }
        } primaryAction: { ids in
            if let item = items.first(where: { ids.contains($0.id) }) {
                open(item)
            }
        }
    }

    private var actionBar: some View {
        HStack {
            if model.moving {
                ProgressView().controlSize(.small)
                Text("Cleaning up…").font(.callout)
            } else if let message = model.message ?? model.moved {
                Text(message).font(.callout).foregroundStyle(model.message == nil ? .secondary : .primary)
                    .lineLimit(2)
            } else if let selected {
                Text([selected.name, formatBytes(selected.bytes), storageShare(selected.bytes, of: model.space?.capacity)]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.callout).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if let item = model.lastTrashed {
                Button("Delete Last Trashed Item…") { model.confirmation = .delete(item) }
                    .disabled(model.moving)
            }
            if let selected {
                if selected.isDirectory {
                    Button("Scan Folder") { navigate(selected.path) }
                }
                Button("Reveal") { reveal(selected) }
                Button("Move to Trash…") { model.confirmation = .trash(selected) }
                    .disabled(!Cleanup.eligible(selected) || model.moving)
            }
        }
        .padding(.horizontal, 22)
        .frame(minHeight: 54)
    }

    private func navigate(_ path: String, reuse: Bool = true, reviewFromHere: Bool = false) {
        guard !model.moving else { return }
        model.selection = nil
        model.search = ""
        model.groupedItems = nil
        model.tab = "Map"
        model.scan(path, reuse: reuse, reviewFromHere: reviewFromHere)
    }

    private func openGroup(_ group: TreemapGroup) {
        guard !model.moving else { return }
        if let folder = group.folder, folder != model.root { navigate(folder) }
        model.selection = nil
        model.groupedItems = group
        model.tab = "Folders"
    }

    private func open(_ item: StorageItem) {
        if item.isDirectory { navigate(item.path) } else { reveal(item) }
    }

    private func reveal(_ item: StorageItem) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Cleanup.userPath(item.path))])
    }

    private func getInfo(_ item: StorageItem) {
        let url = URL(fileURLWithPath: Cleanup.userPath(item.path))
        do {
            try FinderInfo.show(url)
        } catch {
            if (error as NSError).code == Int(errAEEventNotPermitted) {
                reveal(item)
                model.message = "Press ⌘I in Finder, or allow TileSift to control Finder in Privacy & Security → Automation."
            } else {
                model.message = error.localizedDescription
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.showsHiddenFiles = true
        panel.prompt = "Scan"
        if panel.runModal() == .OK, let url = panel.url { navigate(url.resolvingSymlinksInPath().path, reviewFromHere: true) }
    }
}


private struct CurrentScanMeasurement: View {
    @ObservedObject var progress: ScanProgress

    var body: some View {
        LabeledContent("Current scan", value: formatBytes(progress.reading.bytes))
    }
}

private struct ScanCapacityBar: View {
    @ObservedObject var progress: ScanProgress
    let space: VolumeSpace
    let estimate: Int64?
    let complete: Bool
    let running: Bool

    var body: some View {
        let occupied = min(1, max(0, 1 - Double(space.available) / Double(space.capacity)))
        let measured = progress.reading.bytes
        let expected = estimate ?? 0
        let target = expected > 0 ? expected : space.used
        let fraction = complete ? 1 : min(0.99, Double(measured) / Double(max(1, target)))
        let status = complete ? "Scan finished" : (running ? "Scanning" : "Partial scan")
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(.secondary.opacity(0.65))
                    .frame(width: geometry.size.width * occupied)
                Capsule().fill(Color(nsColor: .systemGreen))
                    .frame(width: geometry.size.width * occupied * fraction)
            }
        }
        .frame(height: 8)
        .accessibilityLabel("Disk usage and scan progress")
        .accessibilityValue("\(status), \(formatBytes(measured)) measured, \(formatBytes(space.available)) available")
        .help("\(status) · \(formatBytes(measured)) measured. Green fills the occupied portion when this scan finishes.")
    }
}


struct StorageItemMenu: View {
    let item: StorageItem
    let moving: Bool
    let open: (StorageItem) -> Void
    let reveal: (StorageItem) -> Void
    let getInfo: (StorageItem) -> Void
    let trash: (StorageItem) -> Void

    var body: some View {
        if item.isDirectory { Button("Open Folder") { open(item) }.disabled(moving) }
        Button("Get Info") { getInfo(item) }
        Button("Reveal in Finder") { reveal(item) }
        Divider()
        Button("Move to Trash…", role: .destructive) { trash(item) }
            .disabled(moving || !Cleanup.eligible(item))
    }
}
