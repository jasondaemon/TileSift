import SwiftUI

enum StorageKind: String, CaseIterable {
    case folder = "Folders"
    case application = "Apps"
    case archive = "Archives & images"
    case media = "Media"
    case document = "Documents & code"
    case other = "Other files"

    init(_ item: StorageItem) {
        switch item.url.pathExtension.lowercased() {
        case "app", "appex", "framework", "plugin": self = .application
        default:
            if item.isDirectory {
                self = .folder
                return
            }
            switch item.url.pathExtension.lowercased() {
            case "dmg", "iso", "img", "raw", "qcow2", "zip", "gz", "xz", "7z", "rar", "tar", "pkg", "ipsw":
                self = .archive
            case "mov", "mp4", "mkv", "wav", "aif", "aiff", "mp3", "m4a", "flac", "jpg", "jpeg", "png", "heic", "tiff", "webp", "gif":
                self = .media
            case "pdf", "doc", "docx", "pages", "xlsx", "numbers", "pptx", "key", "rtf", "txt", "md", "csv", "json", "swift", "py", "js", "ts", "html", "css":
                self = .document
            default: self = .other
            }
        }
    }

    var color: Color {
        switch self {
        case .folder: Color(red: 0.13, green: 0.32, blue: 0.62)
        case .application: Color(red: 0.37, green: 0.24, blue: 0.60)
        case .archive: Color(red: 0.54, green: 0.32, blue: 0.09)
        case .media: Color(red: 0.09, green: 0.39, blue: 0.37)
        case .document: Color(red: 0.54, green: 0.22, blue: 0.37)
        case .other: Color(red: 0.30, green: 0.35, blue: 0.43)
        }
    }
}

enum TreemapLayout {
    // Pack consecutive weights into strips, choosing the split with the lowest
    // worst aspect ratio. The caller supplies weights in descending order.
    static func rectangles(weights: [Double], in size: CGSize) -> [CGRect] {
        let total = weights.reduce(0, +)
        guard total > 0, size.width > 0, size.height > 0 else { return [] }
        var bounds = CGRect(origin: .zero, size: size)
        var remainingWeight = total
        var rectangles: [CGRect] = []
        var start = 0

        while start < weights.count, bounds.width > 0, bounds.height > 0 {
            let horizontal = bounds.width < bounds.height
            let shortSide = min(bounds.width, bounds.height)
            let longSide = max(bounds.width, bounds.height)
            let first = weights[start]
            var sum = first
            var end = start + 1
            var worst = aspectRatio(sum: sum, maximum: first, minimum: first,
                                    sideRatio: longSide / shortSide, remainingWeight: remainingWeight)
            while end < weights.count {
                let next = weights[end]
                let candidate = aspectRatio(sum: sum + next, maximum: first, minimum: next,
                                            sideRatio: longSide / shortSide, remainingWeight: remainingWeight)
                if candidate > worst { break }
                worst = candidate
                sum += next
                end += 1
            }

            let thickness = end == weights.count ? longSide : longSide * (sum / remainingWeight)
            var offset: CGFloat = 0
            for index in start..<end {
                let length = index == end - 1 ? shortSide - offset : shortSide * weights[index] / sum
                let rect = horizontal
                    ? CGRect(x: bounds.minX + offset, y: bounds.minY, width: length, height: thickness)
                    : CGRect(x: bounds.minX, y: bounds.minY + offset, width: thickness, height: length)
                rectangles.append(rect)
                offset += length
            }

            if horizontal {
                bounds.origin.y += thickness
                bounds.size.height -= thickness
            } else {
                bounds.origin.x += thickness
                bounds.size.width -= thickness
            }
            remainingWeight -= sum
            start = end
        }
        return rectangles
    }

    private static func aspectRatio(sum: Double, maximum: Double, minimum: Double,
                                    sideRatio: Double, remainingWeight: Double) -> Double {
        let scale = sideRatio * sum * sum / remainingWeight
        return max(scale / minimum, maximum / scale)
    }
}

struct TreemapGroup {
    let folder: String?
    let displayedPaths: Set<String>
}

private struct MapTile: Identifiable {
    let item: StorageItem?
    let title: String
    let bytes: Int64
    let weight: Double
    let color: Color
    let detail: String?
    let isCapacityDifference: Bool
    var group: TreemapGroup?
    var id: String { isCapacityDifference ? "capacity-difference" : (item?.id ?? title) }

    init(_ item: StorageItem, scale: Double = 1) {
        self.item = item
        title = item.name
        bytes = item.bytes
        weight = Double(item.bytes) * scale
        color = StorageKind(item).color
        detail = nil
        isCapacityDifference = false
    }

    init(_ title: String, bytes: Int64, scale: Double = 1, color: Color, detail: String? = nil, isCapacityDifference: Bool = false) {
        item = nil
        self.title = title
        self.bytes = bytes
        weight = Double(bytes) * scale
        self.color = color
        self.detail = detail
        self.isCapacityDifference = isCapacityDifference
    }

    static let headerHeight: CGFloat = 38

    func subdivisions(in size: CGSize) -> [(MapTile, CGRect)] {
        guard size.width >= 124, size.height >= 91, let item, !item.children.isEmpty else { return [] }
        let area = CGSize(width: size.width - 8, height: size.height - Self.headerHeight - 4)
        let frames = Self.readableFrames(items: item.children.map { MapTile($0) }, total: item.bytes,
                                         groupTitle: "Other in this folder", groupColor: color.opacity(0.55), folder: item.path,
                                         in: area)
        return frames.contains { $0.0.item != nil } ? frames : []
    }

    static func tile(at point: CGPoint, in frames: [(Self, CGRect)]) -> Self? {
        guard let (tile, frame) = frames.first(where: { $0.1.insetBy(dx: 1, dy: 1).contains(point) }) else {
            return nil
        }
        let bounds = frame.insetBy(dx: 1, dy: 1)
        let childPoint = CGPoint(x: point.x - bounds.minX - 4, y: point.y - bounds.minY - headerHeight)
        return Self.tile(at: childPoint, in: tile.subdivisions(in: bounds.size)) ?? tile
    }

    static func frames(_ tiles: [Self], in size: CGSize) -> [(Self, CGRect)] {
        let tiles = tiles.filter { $0.weight > 0 }.sorted {
            $0.weight == $1.weight ? $0.id < $1.id : $0.weight > $1.weight
        }
        return Array(zip(tiles, TreemapLayout.rectangles(weights: tiles.map(\.weight), in: size)))
    }

    static func readableFrames(items: [Self], fixed: [Self] = [], total: Int64,
                               scale: Double = 1, groupTitle: String, groupColor: Color,
                               folder: String? = nil, in size: CGSize) -> [(Self, CGRect)] {
        let weight = Double(total) * scale + fixed.reduce(0) { $0 + $1.weight }
        guard weight > 0 else { return [] }
        let minimumWidth: CGFloat = 60
        let minimumHeight: CGFloat = 37
        let fixedIDs = Set(fixed.map(\.id))
        var visible = items.filter {
            $0.weight / weight * size.width * size.height >= minimumWidth * minimumHeight
        }

        while true {
            let remainder = max(0, total - visible.reduce(0) { $0 + $1.bytes })
            let group = Self(groupTitle, bytes: remainder, scale: scale, color: groupColor)
            let layout = frames(visible + fixed + [group], in: size)
            let tiny = Set(layout.compactMap { tile, rect -> String? in
                guard tile.item != nil, rect.width < minimumWidth || rect.height < minimumHeight else { return nil }
                return tile.id
            })
            if tiny.isEmpty {
                let displayedPaths = Set(visible.map(\.id))
                return layout.compactMap { tile, rect in
                    guard fixedIDs.contains(tile.id) || (rect.width >= minimumWidth && rect.height >= minimumHeight) else {
                        return nil
                    }
                    var tile = tile
                    if tile.item == nil, tile.id == group.id {
                        tile.group = TreemapGroup(folder: folder, displayedPaths: displayedPaths)
                    }
                    return (tile, rect)
                }
            }
            visible.removeAll { tiny.contains($0.id) }
        }
    }

}

struct DriveMapSpace {
    let free: Int64
    let unscanned: Int64
    let measuredScale: Double
    let capacity: Int64

    init(capacity: Int64, available: Int64, measured: Int64) {
        self.capacity = max(0, capacity)
        free = min(self.capacity, max(0, available))
        let occupied = self.capacity - free
        unscanned = max(0, occupied - measured)
        measuredScale = measured > occupied ? Double(occupied) / Double(measured) : 1
    }
}

@MainActor
final class ScanProgress: ObservableObject {
    struct Reading {
        let bytes: Int64
        let date: Date
    }

    @Published private(set) var reading = Reading(bytes: 0, date: Date())

    func update(_ bytes: Int64, at date: Date = Date()) {
        reading = Reading(bytes: bytes, date: date)
    }
}

enum ScanStage {
    case scanning(ScanProgress)
    case partial
    case complete

    var isComplete: Bool {
        if case .complete = self { return true }
        return false
    }
}

struct ScanStatus: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stage: ScanStage
    var showsIcon = false
    var compact = false

    var body: some View {
        switch stage {
        case .scanning(let progress):
            ActiveScanStatus(progress: progress) { waiting in
                if waiting {
                    label("Waiting for the filesystem", icon: "clock")
                } else {
                    label("Scanning", icon: "arrow.clockwise", animated: true)
                }
            }
        case .partial:
            label("Partial scan", icon: "pause.circle")
        case .complete:
            label("Scan complete", icon: "checkmark.circle")
        }
    }

    private func label(_ title: String, icon: String, animated: Bool = false) -> some View {
        HStack(spacing: 5) {
            if showsIcon {
                if animated && !reduceMotion {
                    ProgressView().controlSize(.small)
                        .scaleEffect(0.72)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: icon)
                }
            }
            if !compact {
                Text(title).lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

private struct ActiveScanStatus<Content: View>: View {
    @ObservedObject var progress: ScanProgress
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            content(context.date.timeIntervalSince(progress.reading.date) >= 8)
        }
    }
}

struct StorageTreemap: View {
    let items: [StorageItem]
    let drive: DriveMapSpace?
    let capacity: Int64?
    let measured: Int64
    let selection: String?
    let select: (StorageItem) -> Void
    let open: (StorageItem) -> Void
    let reveal: (StorageItem) -> Void
    let getInfo: (StorageItem) -> Void
    let trash: (StorageItem) -> Void
    let showList: () -> Void
    let openGroup: (TreemapGroup) -> Void
    let moving: Bool
    let scanStage: ScanStage
    var usesSavedSnapshot = false

    private var reportsCompletedSnapshot: Bool { scanStage.isComplete || usesSavedSnapshot }

    private var capacityTiles: [MapTile] {
        guard let drive else { return [] }
        return [
            MapTile("Free space", bytes: drive.free,
                    color: Color(red: 0.16, green: 0.45, blue: 0.26),
                    detail: "Available storage"),
            MapTile(reportsCompletedSnapshot ? "Accounting difference" : "Unscanned space", bytes: drive.unscanned,
                    color: Color(red: 0.38, green: 0.37, blue: 0.41),
                    detail: capacityDifferenceDetail(drive), isCapacityDifference: true)
        ]
    }

    private func capacityDifferenceDetail(_ drive: DriveMapSpace) -> String {
        let occupied = formatBytes(drive.capacity - drive.free)
        let scanned = formatBytes(measured)
        if reportsCompletedSnapshot {
            return "\(occupied) reported occupied minus \(scanned) in measured file allocations. The totals reflect different scopes and accounting for shared blocks, unreadable files, other volumes, and filesystem overhead."
        }
        return "\(occupied) reported occupied minus \(scanned) measured so far. This amount also reflects storage outside the scan’s scope."
    }

    var body: some View {
        let positive = items.filter { $0.bytes > 0 }
        let scale = drive?.measuredScale ?? 1
        let visible = positive.prefix(160)
        let total = drive == nil ? positive.reduce(0) { $0 + $1.bytes } : measured
        let summary = capacityTiles
        let tiles = visible.map { MapTile($0, scale: scale) }
        let actions = TileActions(selection: selection, capacity: capacity, moving: moving, select: select,
                                  open: open, reveal: reveal, getInfo: getInfo, trash: trash, openGroup: openGroup)

        VStack(alignment: .leading, spacing: 8) {
            if total > 0 || summary.contains(where: { $0.weight > 0 }) {
                GeometryReader { geometry in
                    let frames = MapTile.readableFrames(items: tiles, fixed: summary, total: total, scale: scale,
                                                       groupTitle: "Other measured items", groupColor: StorageKind.other.color,
                                                       in: geometry.size)
                    ZStack(alignment: .topLeading) {
                        Color(nsColor: .controlBackgroundColor)
                        ForEach(frames, id: \.0.id) { tile, rect in
                            if rect.width > 2 && rect.height > 2 {
                                TreemapTile(tile: tile, size: CGSize(width: rect.width - 2, height: rect.height - 2),
                                            depth: 1, actions: actions)
                                    .overlay(alignment: .bottomLeading) {
                                        if tile.isCapacityDifference && rect.width >= 28 && rect.height >= 40 {
                                            ScanStatus(stage: scanStage, showsIcon: true, compact: rect.width < 164 || rect.height < 68)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .environment(\.colorScheme, .dark)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 3)
                                                .background(.black.opacity(0.30), in: RoundedRectangle(cornerRadius: 4))
                                                .padding(4)
                                                .allowsHitTesting(false)
                                        }
                                    }
                                    .position(x: rect.midX, y: rect.midY)
                            }
                        }
                    }
                    .overlay {
                        TreemapMouseInput { location, doubleClick in
                            guard !moving, let tile = MapTile.tile(at: location, in: frames) else { return nil }
                            if let item = tile.item {
                                return doubleClick ? { open(item) } : { select(item) }
                            }
                            if doubleClick, let group = tile.group { return { openGroup(group) } }
                            return nil
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Storage treemap")
                }
            } else {
                ContentUnavailableView {
                    Label(items.isEmpty ? "No matching items" : "No allocated space", systemImage: "square.grid.3x3")
                } actions: {
                    if !items.isEmpty { Button("Show List", action: showList) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 10) {
                ForEach(summary) { tile in
                    legend(tile.title, color: tile.color)
                        .help(tile.detail ?? "")
                }
                if !summary.isEmpty { Divider().frame(height: 10) }
                ForEach(StorageKind.allCases, id: \.self) { kind in
                    legend(kind.rawValue, color: kind.color)
                }
                Spacer(minLength: 0)
            }
            .lineLimit(1)
            .padding(.bottom, 9)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 22)
    }

    private func legend(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 9, height: 9)
            Text(title)
        }
        .accessibilityElement(children: .combine)
    }
}

// A single AppKit mouse surface uses the same rectangles as the renderer.
// It observes only clicks in its window and leaves right-click menus to SwiftUI.
private struct TreemapMouseInput: NSViewRepresentable {
    let action: (CGPoint, Bool) -> (() -> Void)?

    func makeNSView(context: Context) -> ClickSurface { ClickSurface() }

    func updateNSView(_ view: ClickSurface, context: Context) {
        view.action = action
    }

    static func dismantleNSView(_ view: ClickSurface, coordinator: ()) {
        view.stopMonitoring()
    }

    final class ClickSurface: NSView {
        var action: ((CGPoint, Bool) -> (() -> Void)?)?
        private var monitor: Any?
        private var mouseDown: CGPoint?
        private var openingAction: (() -> Void)?

        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                self?.handle(event)
                return event
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            openingAction = nil
            mouseDown = nil
        }

        private func handle(_ event: NSEvent) {
            guard let window, event.window === window, window.attachedSheet == nil else { return }
            let point = convert(event.locationInWindow, from: nil)
            if event.type == .leftMouseDown {
                mouseDown = bounds.contains(point) ? point : nil
                if event.clickCount != 2 || mouseDown == nil { openingAction = nil }
                return
            }

            defer { mouseDown = nil }
            guard let mouseDown, bounds.contains(point),
                  abs(point.x - mouseDown.x) < 5, abs(point.y - mouseDown.y) < 5 else { return }
            if event.clickCount == 1 {
                // Keep the first tile as the double-click target even if the
                // scan changes the layout between the two mouse events.
                openingAction = action?(point, true)
                if let select = action?(point, false) { DispatchQueue.main.async(execute: select) }
            } else if event.clickCount == 2 {
                if let open = openingAction ?? action?(point, true) { DispatchQueue.main.async(execute: open) }
                openingAction = nil
            }
        }
    }
}

private struct TileActions {
    let selection: String?
    let capacity: Int64?
    let moving: Bool
    let select: (StorageItem) -> Void
    let open: (StorageItem) -> Void
    let reveal: (StorageItem) -> Void
    let getInfo: (StorageItem) -> Void
    let trash: (StorageItem) -> Void
    let openGroup: (TreemapGroup) -> Void
}

private struct TreemapTile: View {
    let tile: MapTile
    let size: CGSize
    let depth: Int
    let actions: TileActions

    private var selected: Bool { tile.item != nil && tile.id == actions.selection }


    var body: some View {
        let headerHeight = MapTile.headerHeight
        let children = tile.subdivisions(in: size)
        let shape = RoundedRectangle(cornerRadius: 4)
        let isContainer = !children.isEmpty
        let outlineOpacity = isContainer ? 0.42 : (depth == 1 ? 0.22 : 0.34)
        ZStack(alignment: .topLeading) {
            shape
                .fill(tile.color)
                .overlay {
                    if isContainer {
                        shape.fill(.black.opacity(depth == 1 ? 0.33 : 0.18))
                    }
                }
                .allowsHitTesting(false)
            tileControl(height: children.isEmpty ? size.height : headerHeight, compact: !children.isEmpty)
            ForEach(children, id: \.0.id) { child, rect in
                if rect.width > 2 && rect.height > 2 {
                    TreemapTile(tile: child, size: CGSize(width: rect.width - 2, height: rect.height - 2),
                                depth: depth + 1, actions: actions)
                        .position(x: rect.midX + 4, y: rect.midY + headerHeight)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            shape.strokeBorder(.white.opacity(selected ? 1 : outlineOpacity), lineWidth: selected ? 2 : 1)
                .allowsHitTesting(false)
        }
        .clipped()
    }

    @ViewBuilder
    private func tileControl(height: CGFloat, compact: Bool) -> some View {
        let summary = storageShare(tile.bytes, of: actions.capacity).map {
            "\(formatBytes(tile.bytes)) · \($0)"
        } ?? formatBytes(tile.bytes)
        let clickable = tile.item != nil || tile.group != nil
        let face = ZStack(alignment: .topLeading) {
            Color.clear
            if size.width >= 46 && height >= 21 {
                VStack(alignment: .leading, spacing: compact ? 1 : 3) {
                    Text(tile.title)
                        .font(size.width >= 190 && height >= 100 ? .title3.weight(.semibold) : .callout.weight(.semibold))
                        .lineLimit(compact || height < 80 ? 1 : 2)
                    if height >= 44 || (compact && size.width >= 84) {
                        Text(summary).font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.83))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(.white)
                .padding(compact ? 5 : 7)
                .allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: height, alignment: .topLeading)
        .contentShape(Rectangle())
        .help([tile.item?.path ?? tile.title, summary, tile.detail].compactMap { $0 }.joined(separator: " · "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tile.title)
        .accessibilityValue(summary)

        if clickable {
            face
                .contextMenu {
                    if let item = tile.item {
                        StorageItemMenu(item: item, moving: actions.moving, open: actions.open,
                                        reveal: actions.reveal, getInfo: actions.getInfo, trash: actions.trash)
                    } else if let group = tile.group {
                        Button("Show Grouped Items") { actions.openGroup(group) }
                            .disabled(actions.moving)
                    }
                }
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction {
                    guard !actions.moving else { return }
                    if let item = tile.item {
                        actions.open(item)
                    } else if let group = tile.group {
                        actions.openGroup(group)
                    }
                }
                .accessibilityAction(named: Text("Select")) {
                    if !actions.moving, let item = tile.item { actions.select(item) }
                }
        } else {
            face.accessibilityAddTraits(.isStaticText)
        }
    }
}

func storageShare(_ bytes: Int64, of capacity: Int64?) -> String? {
    guard let capacity, capacity > 0, bytes > 0 else { return nil }
    let fraction = Double(bytes) / Double(capacity)
    return fraction < 0.0001 ? "<0.01% of drive" : "\(fraction.formatted(.percent.precision(.fractionLength(0...2)))) of drive"
}
