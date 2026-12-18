import AppKit
import SwiftUI

struct TileSiftApp: App {
    var body: some Scene {
        WindowGroup("TileSift") {
            DriveView()
                .frame(minWidth: 880, minHeight: 580)
        }
        .defaultSize(width: 1080, height: 730)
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
    private static let preference = "reviewedFullDiskAccessSetup"

    static var wasReviewed: Bool { UserDefaults.standard.bool(forKey: preference) }

    static func markReviewed() {
        UserDefaults.standard.set(true, forKey: preference)
    }

    static func openSettings() {
        let workspace = NSWorkspace.shared
        if let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"),
           workspace.open(pane) {
            return
        }
        if let settings = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            workspace.open(settings)
        }
    }
}

@MainActor
private final class DriveModel: ObservableObject {
    @Published var showDiskAccessSetup = !DiskAccessSetup.wasReviewed
    @Published var tab = "Map"
    @Published var search = ""
    @Published var selection: String?
    @Published var confirmation: CleanupConfirmation?
    @Published var root = StorageScanner.dataVolume
    @Published var result: ScanResult?
    @Published var review: [ReviewFolder] = []
    @Published private(set) var reviewScope = StorageScanner.dataVolume
    @Published var space: VolumeSpace?
    @Published private(set) var estimate: Int64?
    @Published private(set) var lastScanUpdate = Date()
    @Published private(set) var partial = false
    @Published private(set) var running = false
    @Published private(set) var backgroundCount = 0
    @Published var message: String?
    @Published var moved: String?
    @Published var lastTrashed: TrashedItem?
    @Published var moving = false
    private struct ActiveScan {
        let path: String
        let id: UUID
        let task: Task<ScanResult, Error>
        let estimate: Int64?
        var snapshot: ScanResult?
        var updated = Date()
    }

    private var activeScans: [ActiveScan] = []
    private var recentScans: [(path: String, result: ScanResult)] = []

    func scan(_ path: String, reuse: Bool = false, reviewFromHere: Bool = false) {
        guard !moving else { return }
        if reviewFromHere && path != reviewScope {
            reviewScope = path
            review = []
        }
        root = path
        space = VolumeSpace(path)
        selection = nil
        message = nil

        if reuse, let active = activeScans.first(where: { $0.path == path }) {
            result = active.snapshot
            lastScanUpdate = active.updated
            estimate = active.estimate
            partial = true
            updateScanStatus()
            return
        }
        if reuse, let cached = recentScans.last(where: { $0.path == path }) {
            estimate = cached.result.bytes
            apply(cached.result, for: path)
            updateScanStatus()
            return
        }

        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        estimate = recentScans.last { $0.path == path }?.result.bytes
            ?? recentScans.last { $0.path == parent }?.result.folders.first { $0.path == path }?.bytes
        cancelScan(for: path)
        recentScans.removeAll { $0.path == path }
        // Keep the wider review scan available as the user drills into folders.
        if activeScans.count >= 3 {
            let candidate = activeScans.first { $0.path != reviewScope } ?? activeScans[0]
            cancelScan(for: candidate.path)
        }
        result = nil
        lastScanUpdate = Date()
        partial = true
        let id = UUID()
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            try StorageScanner.scan(path) { snapshot in
                Task { @MainActor [weak self] in self?.publish(snapshot, for: path, id: id) }
            }
        }
        activeScans.append(ActiveScan(path: path, id: id, task: task, estimate: estimate))
        updateScanStatus()
        Task {
            let outcome = await task.result
            guard activeScans.contains(where: { $0.id == id }) else { return }
            activeScans.removeAll { $0.id == id }
            updateScanStatus()
            switch outcome {
            case .success(let output):
                recentScans.append((path, output))
                if recentScans.count > 12 { recentScans.removeFirst() }
                apply(output, for: path)
                if root == path { space = VolumeSpace(path) }
            case .failure(let error):
                if root == path {
                    partial = result != nil
                    message = error.localizedDescription
                }
            }
        }
    }

    private func publish(_ snapshot: ScanResult, for path: String, id: UUID) {
        guard let index = activeScans.firstIndex(where: { $0.id == id }),
              snapshot.visited > (activeScans[index].snapshot?.visited ?? 0) else { return }
        let updated = Date()
        activeScans[index].snapshot = snapshot
        activeScans[index].updated = updated
        if path == root {
            lastScanUpdate = updated
            result = snapshot
        }
        if path == reviewScope { review = snapshot.review }
    }

    private func apply(_ output: ScanResult, for path: String) {
        if path == root {
            result = output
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

    private func invalidateReview(at path: String) {
        let path = Cleanup.userPath(path)
        review.removeAll { candidate in
            candidate.path == path || candidate.path.hasPrefix(path + "/") || path.hasPrefix(candidate.path + "/")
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
                stopAll()
                recentScans.removeAll()
                invalidateReview(at: item.path)
                invalidateReview(at: StorageScanner.home + "/.Trash")
                moved = "Moved “\(item.name)” to Trash."
                scan(root)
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
                let wasScanning = running
                stopAll()
                recentScans.removeAll()
                invalidateReview(at: item.url.path)
                moved = "Permanently deleted “\(item.original.name)”."
                moving = false
                if wasScanning || root == StorageScanner.home + "/.Trash" {
                    scan(root)
                } else {
                    space = VolumeSpace(root)
                }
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
        guard !model.search.isEmpty else { return all }
        return all.filter { $0.path.localizedStandardContains(model.search) }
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
    }

    private var diskAccessSetup: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "internaldrive.fill")
                .font(.system(size: 42))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Scan more of your Mac").font(.largeTitle.weight(.semibold))
            Text("Full Disk Access lets TileSift measure protected folders during a scan. TileSift processes scan results on your Mac.")
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("In System Settings, go to Privacy & Security → Full Disk Access and add or enable TileSift. If macOS asks you to quit the app, reopen it to start scanning.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Open System Settings", systemImage: "arrow.up.right.square") {
                    DiskAccessSetup.markReviewed()
                    DiskAccessSetup.openSettings()
                }
                .buttonStyle(.borderedProminent)
                Button("Continue to Scan") {
                    DiskAccessSetup.markReviewed()
                    model.showDiskAccessSetup = false
                }
            }
            .controlSize(.large)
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
                    breadcrumb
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

    private func storageBar(_ space: VolumeSpace) -> some View {
        let occupied = min(1, max(0, 1 - Double(space.available) / Double(space.capacity)))
        let measured = model.result?.bytes ?? 0
        let complete = model.result != nil && !model.partial
        let target = (model.estimate ?? 0) > 0 ? (model.estimate ?? 0) : space.used
        let progress = complete ? 1 : min(0.99, Double(measured) / Double(max(1, target)))
        let status = complete ? "Scan finished" : (model.running ? "Scanning" : "Partial scan")

        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(.secondary.opacity(0.65))
                    .frame(width: geometry.size.width * occupied)
                Capsule().fill(Color(nsColor: .systemGreen))
                    .frame(width: geometry.size.width * occupied * progress)
            }
        }
        .frame(height: 8)
        .accessibilityLabel("Disk usage and scan progress")
        .accessibilityValue("\(status), \(formatBytes(measured)) measured, \(formatBytes(space.available)) available")
        .help("\(status) · \(formatBytes(measured)) measured. Green fills the occupied portion when this scan finishes.")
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
                    TextField("Filter results", text: $model.search)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 190)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
                if model.tab == "Map" {
                    StorageTreemap(items: items, drive: driveMapSpace(measured: result.bytes),
                                   capacity: model.space?.capacity, measured: result.bytes, selection: model.selection,
                                   select: { model.selection = $0.id }, open: open, reveal: reveal,
                                   trash: { model.confirmation = .trash($0) },
                                   showList: { model.tab = "Folders" }, moving: model.moving, scanStage: scanStage)
                } else {
                    itemTable
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        ScanStatus(stage: scanStage).fontWeight(.semibold)
                        Text("\(formatBytes(result.bytes)) measured · \(result.visited.formatted()) entries · \(result.unreadable.formatted()) unreadable · \(result.mountPoints.formatted()) mount points skipped")
                            .fontWeight(.medium)
                    }
                    if result.cloudPlaceholders > 0 {
                        Text("\(result.cloudPlaceholders.formatted()) cloud placeholders · Local disk usage only")
                    }
                    Text("File sizes are estimates. Shared APFS blocks and inaccessible files can affect the totals.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 22)
                .padding(.vertical, 10)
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
        if model.running { return .scanning(lastUpdate: model.lastScanUpdate) }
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
                if item.isDirectory {
                    Button("Scan Folder") { navigate(item.path) }
                }
                Button("Reveal in Finder") { reveal(item) }
                if Cleanup.eligible(item) {
                    Button("Move to Trash…", role: .destructive) { model.confirmation = .trash(item) }
                        .disabled(model.moving)
                }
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
            } else {
                Text(model.tab == "Map" ? "Double-click a folder to open it." : "Select an item to review it.")
                    .font(.callout).foregroundStyle(.secondary)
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
        model.tab = "Map"
        model.scan(path, reuse: reuse, reviewFromHere: reviewFromHere)
    }

    private func open(_ item: StorageItem) {
        if item.isDirectory { navigate(item.path) } else { reveal(item) }
    }

    private func reveal(_ item: StorageItem) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Cleanup.userPath(item.path))])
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
