import SwiftUI

struct GrowthView: View {
    let comparison: ScanComparison?
    let open: (StorageItem) -> Void

    var body: some View {
        if let comparison {
            VStack(alignment: .leading, spacing: 10) {
                Text("Comparing \(comparison.previous.formatted(date: .abbreviated, time: .shortened)) with \(comparison.current.formatted(date: .abbreviated, time: .shortened))")
                    .font(.headline)
                Text("New files have a creation date after the earlier scan. First seen means the earlier map did not retain the file.")
                    .foregroundStyle(.secondary)
                if comparison.coverageChanged {
                    Label("Scan coverage changed. Some differences may reflect access or cloud availability.",
                          systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
                if comparison.growth.isEmpty {
                    ContentUnavailableView("No Growth Found", systemImage: "chart.line.uptrend.xyaxis")
                } else {
                    List {
                        ForEach([ScanComparison.Growth.Kind.new, .grew, .firstSeen], id: \.self) { kind in
                            let changes = comparison.growth.filter { $0.kind == kind }
                            if !changes.isEmpty {
                                Section(kind.rawValue) {
                                    ForEach(changes) { change in growthRow(change) }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 12)
        } else {
            ContentUnavailableView("Two Scans Needed", systemImage: "chart.line.uptrend.xyaxis",
                                   description: Text("Complete two scans of this location to see what grew."))
        }
    }
    private func growthRow(_ change: ScanComparison.Growth) -> some View {
        Button {
            open(change.item)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Label(change.item.name, systemImage: change.item.isDirectory ? "folder" : "doc")
                    Text(Cleanup.userPath(change.item.path))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .truncationMode(.middle)
                }
                Spacer()
                Text((change.kind == .firstSeen ? "" : "+") + formatBytes(change.bytes)).monospacedDigit()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 3)
    }

}

struct CleanupReviewSheet: View {
    let plan: CleanupPlan
    let execute: (CleanupPlan) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review Selected Items").font(.title2.weight(.semibold))
            CleanupPreviewList(items: plan.items, selected: nil)
            Text("\(plan.items.count) items · \(formatBytes(plan.bytes)) measured on disk")
            Text("Empty Trash to reclaim space. Shared disk blocks can reduce the amount recovered.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Move to Trash", role: .destructive) {
                    dismiss()
                    execute(plan)
                }
                .disabled(plan.items.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 620, height: 430)
    }
}

@MainActor
private final class JunkCleanupState: ObservableObject {
    @Published var categories: Set<JunkCleanup.Category> = [.reports]
    @Published var preview: JunkCleanup.Preview?
    @Published var selected = Set<String>()
    @Published var scanning = false
    @Published var error: String?
    var task: Task<Void, Never>?
}

struct JunkCleanupSheet: View {
    let execute: (CleanupPlan) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state = JunkCleanupState()

    var body: some View {
        let plan = CleanupPlan(state.preview?.items.filter { state.selected.contains($0.id) } ?? [], categories: state.categories)
        VStack(alignment: .leading, spacing: 12) {
            Text("Clean Up Junk").font(.title2.weight(.semibold))
            Text("TileSift finds older files in your user Library. Review the results before moving them to Trash.")
                .foregroundStyle(.secondary)
            ForEach(JunkCleanup.Category.allCases) { category in
                Toggle("\(category.rawValue) · \(category.days)+ days old", isOn: Binding(
                    get: { state.categories.contains(category) },
                    set: { enabled in
                        if enabled { state.categories.insert(category) } else { state.categories.remove(category) }
                        state.preview = nil
                        state.selected = []
                        state.error = nil
                    }
                ))
                .disabled(state.scanning)
            }
            if state.categories.contains(.caches) {
                Text("Quit apps whose caches you plan to clear. They may need to rebuild or download cached data.")
                    .foregroundStyle(.secondary)
            }
            if let error = state.error {
                Text(error).foregroundStyle(.secondary)
                Spacer()
            } else if let preview = state.preview {
                if preview.items.isEmpty {
                    ContentUnavailableView("No Matching Files", systemImage: "checkmark.circle")
                } else {
                    if preview.matches > preview.items.count {
                        Text("Showing the \(preview.items.count) largest of \(preview.matches.formatted()) matches.")
                            .foregroundStyle(.secondary)
                    }
                    CleanupPreviewList(items: preview.items, selected: $state.selected)
                    Text("\(plan.items.count) selected · \(formatBytes(plan.bytes)) measured on disk")
                }
                if preview.skippedLocations > 0 {
                    Text("\(preview.skippedLocations.formatted()) locations could not be inspected.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Spacer()
                if state.scanning { ProgressView("Looking for older files…") }
                Spacer()
            }
            Text("Empty Trash to reclaim space. Shared disk blocks can reduce the amount recovered.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                if state.preview == nil {
                    Button("Find Junk") { discover() }
                        .disabled(state.categories.isEmpty || state.scanning)
                } else {
                    Button("Move Selected to Trash", role: .destructive) {
                        dismiss()
                        execute(plan)
                    }
                    .disabled(plan.items.isEmpty)
                }
            }
        }
        .padding(22)
        .frame(width: 650, height: 520)
        .onDisappear { state.task?.cancel() }
    }

    private func discover() {
        state.scanning = true
        state.error = nil
        let categories = state.categories
        let worker = Task.detached(priority: .utility) { try JunkCleanup.discover(categories) }
        state.task = Task {
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            state.task = nil
            state.scanning = false
            switch result {
            case .success(let output):
                state.preview = output
                state.selected = Set(output.items.map(\.id))
            case .failure(let failure):
                state.error = failure.localizedDescription
            }
        }
    }
}

private struct CleanupPreviewList: View {
    let items: [StorageItem]
    let selected: Binding<Set<String>>?

    var body: some View {
        List(items) { item in
            HStack {
                if let selected {
                    Toggle("Include \(item.name)", isOn: Binding(
                        get: { selected.wrappedValue.contains(item.id) },
                        set: { enabled in
                            if enabled { selected.wrappedValue.insert(item.id) }
                            else { selected.wrappedValue.remove(item.id) }
                        }
                    ))
                    .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name)
                    Text(Cleanup.userPath(item.path))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Text(formatBytes(item.bytes)).monospacedDigit()
            }
        }
    }
}
