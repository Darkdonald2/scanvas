import SwiftUI
import simd

/// The measuring tool's state for one open project: the current (unsaved) result, the saved list in
/// `measurements.json`, and what the 3D viewer should draw. Used from SwiftUI on the main thread only; the viewer
/// reports taps through `handle`, which also runs on the main thread (gesture recogniser).
final class MeasureSession: ObservableObject {
    @Published private(set) var measuring = false
    @Published private(set) var heightMode = false
    /// The last finished measurement, until it is saved or replaced.
    @Published private(set) var pending: SavedMeasurement?
    @Published private(set) var justSaved = false
    /// Shown instead of a number (height mode when a ray found nothing).
    @Published private(set) var message: String?
    /// Where `pending` came from when it was not measured on the model ("from the room plan").
    @Published private(set) var pendingSource: String?
    @Published private(set) var saved: [SavedMeasurement] = []
    @Published private(set) var showAll = false
    @Published private(set) var focusedID: UUID?
    @Published private(set) var focus: MeasureFocus?
    @Published var showList = false

    private var fileURL: URL?

    /// Reads `measurements.json`; a missing or unreadable file gives an empty list.
    func load(from url: URL) {
        fileURL = url
        let list = SavedMeasurementFile.load(url)
        if list != saved { saved = list }
    }

    func toggleMeasuring() {
        measuring.toggle()
        clearCurrent()
    }

    func setHeightMode(_ on: Bool) {
        guard on != heightMode else { return }
        heightMode = on
        clearCurrent()
    }

    func setShowAll(_ on: Bool) {
        guard on != showAll else { return }
        showAll = on
        if !on && focusedID != nil { focusedID = nil }
    }

    private func clearCurrent() {
        if pending != nil { pending = nil }
        if message != nil { message = nil }
        if pendingSource != nil { pendingSource = nil }
        if justSaved { justSaved = false }
    }

    func handle(_ event: MeasureEvent) {
        clearCurrent()
        switch event {
        case .firstPoint:
            break
        case .distance(let a, let b):
            pending = SavedMeasurement(a: a, b: b, kind: .distance)
        case .height(let floor, let ceiling):
            pending = SavedMeasurement(a: floor, b: ceiling, kind: .height)
        case .heightFromPlan(let floor, let ceiling):
            pending = SavedMeasurement(a: floor, b: ceiling, kind: .height)
            pendingSource = String(localized: "from the room plan")
        case .heightMissing(let noCeiling, let noFloor):
            var lines: [String] = []
            if noCeiling { lines.append(String(localized: "No ceiling found above this point")) }
            if noFloor { lines.append(String(localized: "No floor found below this point")) }
            message = lines.joined(separator: "\n")
        }
    }

    /// Text for the status capsule.
    func status(_ units: UnitSystem) -> String {
        if let message { return message }
        if let pending {
            let source = pendingSource.map { " (" + $0 + ")" } ?? ""
            let value: String = units.length(pending.length) + source
            return pending.kind == .height ? String(localized: "Height: \(value)") : String(localized: "Distance: \(value)")
        }
        return heightMode ? String(localized: "Tap a point to measure floor to ceiling") : String(localized: "Tap two points on the model")
    }

    func savePending() {
        guard var m = pending, !justSaved else { return }
        m.label = defaultName(for: m.kind)
        if pendingSource != nil { m.label = defaultName(for: m.kind) + " (room plan)" }
        saved.append(m)
        justSaved = true
        persist()
    }

    private func defaultName(for kind: SavedMeasurementKind) -> String {
        let base = kind == .height ? "Height " : "Distance "
        let names = Set(saved.compactMap { $0.label })
        var n = saved.filter { $0.kind == kind }.count + 1
        while names.contains(base + String(n)) { n += 1 }
        return base + String(n)
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = saved.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let label: String? = trimmed.isEmpty ? nil : trimmed
        guard saved[i].label != label else { return }
        saved[i].label = label
        persist()
    }

    func delete(_ id: UUID) {
        guard saved.contains(where: { $0.id == id }) else { return }
        saved.removeAll { $0.id == id }
        if focusedID == id { focusedID = nil }
        persist()
    }

    /// Draws this one highlighted and turns the camera toward it.
    func select(_ id: UUID) {
        guard let m = saved.first(where: { $0.id == id }) else { return }
        if focusedID != id { focusedID = id }
        let token = (focus?.token ?? 0) + 1
        focus = MeasureFocus(a: m.a, b: m.b, token: token)
    }

    /// The saved lines the viewer should draw: all while "Show all" is on, otherwise only the selected one.
    func overlays(_ units: UnitSystem) -> [MeasureOverlay] {
        var out: [MeasureOverlay] = []
        for (i, m) in saved.enumerated() where showAll || m.id == focusedID {
            let text = m.title(number: i + 1) + " · " + units.length(m.length)
            out.append(MeasureOverlay(id: m.id, a: m.a, b: m.b, text: text, highlighted: m.id == focusedID))
        }
        return out
    }

    private func persist() {
        guard let fileURL else { return }
        do {
            try SavedMeasurementFile.save(saved, to: fileURL)
        } catch {
            print("Saving measurements failed: \(error)")
        }
    }
}

/// Above the viewer's bottom bar while measuring: distance/height switch, the result and "Save".
struct MeasureStatusBar: View {
    @ObservedObject var session: MeasureSession
    let units: UnitSystem

    var body: some View {
        VStack(spacing: 8) {
            Picker("Measure", selection: Binding(get: { session.heightMode }, set: { session.setHeightMode($0) })) {
                Text("Distance").tag(false)
                Text("Height").tag(true)
            }
            .pickerStyle(.segmented).frame(maxWidth: 220)
            HStack(spacing: 8) {
                Text(session.status(units))
                    .font(.callout.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                if session.pending != nil {
                    Button { session.savePending() } label: {
                        Label(session.justSaved ? "Saved" : "Save", systemImage: session.justSaved ? "checkmark" : "square.and.arrow.down")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(session.justSaved ? Color(white: 0.2) : Color.accentColor, in: Capsule())
                            .foregroundStyle(session.justSaved ? Color.white : Color.black)
                    }
                    .disabled(session.justSaved)
                }
            }
        }
    }
}

/// The list button and the ruler, for the viewer's bottom bar.
struct MeasureButtons: View {
    @ObservedObject var session: MeasureSession

    var body: some View {
        HStack(spacing: 10) {
            Button { session.showList = true } label: {
                Image(systemName: "list.bullet").padding(10)
                    .background(Color(white: 0.2), in: Circle())
                    .foregroundStyle(Color.white)
            }
            .accessibilityLabel("Measurements")
            Button { session.toggleMeasuring() } label: {
                Image(systemName: "ruler").padding(10)
                    .background(session.measuring ? Color.accentColor : Color(white: 0.2), in: Circle())
                    .foregroundStyle(session.measuring ? Color.black : Color.white)
            }
            .accessibilityLabel("Measure")
        }
    }
}

/// Saved measurements: lengths in the user's units, rename, delete, tap to show one in 3D, "Show all".
struct MeasurementsSheet: View {
    @ObservedObject var session: MeasureSession
    let units: UnitSystem
    @Environment(\.dismiss) private var dismiss
    @State private var renamingID: UUID?
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Show all", isOn: Binding(get: { session.showAll }, set: { session.setShowAll($0) }))
                } footer: {
                    Text("Draws every saved measurement with its label in the 3D view.")
                }
                Section {
                    if session.saved.isEmpty {
                        Text("Nothing saved yet. Turn on the ruler, measure, then tap Save.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(session.saved.enumerated()), id: \.element.id) { i, m in
                        row(m, number: i + 1)
                    }
                } header: {
                    Text("Saved")
                } footer: {
                    if !session.saved.isEmpty { Text("Tap one to show it in the 3D view. Swipe left to rename or delete.") }
                }
            }
            .navigationTitle("Measurements")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert("Rename measurement", isPresented: Binding(get: { renamingID != nil }, set: { if !$0 { renamingID = nil } })) {
                TextField("Name", text: $newName)
                Button("Save") {
                    if let id = renamingID { session.rename(id, to: newName) }
                    renamingID = nil
                }
                Button("Cancel", role: .cancel) { renamingID = nil }
            }
        }
    }

    private func row(_ m: SavedMeasurement, number: Int) -> some View {
        Button {
            session.select(m.id)
            dismiss()
        } label: {
            HStack {
                Image(systemName: m.kind == .height ? "arrow.up.and.down" : "ruler")
                    .foregroundStyle(.secondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.title(number: number)).foregroundStyle(.primary)
                    Text(m.kind == .height ? "Floor to ceiling" : "Distance").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(units.length(m.length)).font(.body.weight(.semibold)).monospacedDigit().foregroundStyle(.primary)
                if m.id == session.focusedID {
                    Image(systemName: "eye").foregroundStyle(Color.orange)
                }
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { session.delete(m.id) } label: { Label("Delete", systemImage: "trash") }
            Button { startRename(m, number: number) } label: { Label("Rename", systemImage: "pencil") }
                .tint(.blue)
        }
        .contextMenu {
            Button { startRename(m, number: number) } label: { Label("Rename", systemImage: "pencil") }
            Button(role: .destructive) { session.delete(m.id) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func startRename(_ m: SavedMeasurement, number: Int) {
        newName = m.title(number: number)
        renamingID = m.id
    }
}
