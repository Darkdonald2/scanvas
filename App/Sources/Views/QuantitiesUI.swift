import SwiftUI
import simd

/// The quantities of one open scan (plan D2): a Room plan's or a Space mesh's.
enum ScanQuantities {
    case room(RoomQuantities)
    case space(SpaceQuantities)

    /// Works the quantities out. Slow for big meshes (a sort over every edge): call it off the main thread.
    static func compute(kind: ScanKind, plan: PlanModel?, mesh: MeshData?, textured: TexturedMesh?) -> ScanQuantities? {
        switch kind {
        case .room:
            guard let plan else { return nil }
            return .room(RoomQuantities.compute(plan))
        case .space:
            if let mesh, !mesh.isEmpty {
                return .space(SpaceQuantities.compute(positions: mesh.positions, indices: mesh.indices))
            }
            // No mesh.bin: use the textured model's triangles (pages repeat corners; the edge count joins them).
            guard let textured else { return nil }
            var all = MeshData()
            for page in textured.pages { all.append(page.asMesh) }
            all.append(textured.untextured)
            guard !all.isEmpty else { return nil }
            return .space(SpaceQuantities.compute(positions: all.positions, indices: all.indices))
        default:
            return nil
        }
    }

    struct Item: Identifiable {
        var id: String { name }
        var name: String
        var value: String
    }

    /// The short list shown on the project page.
    func items(_ units: UnitSystem) -> [Item] {
        let na = String(localized: "not available")
        switch self {
        case .room(let q):
            return [
                Item(name: String(localized: "Floor area"), value: q.floorArea.map { units.area($0) } ?? na),
                Item(name: String(localized: "Wall area"), value: units.area(q.wallNetArea)),
                Item(name: String(localized: "Ceiling height"), value: q.ceilingHeight.map { units.length($0) } ?? na),
                Item(name: String(localized: "Volume"), value: q.volume.map { units.volume($0) } ?? na),
            ]
        case .space(let q):
            var list = [
                Item(name: String(localized: "Floor area, approximate"), value: q.floorArea.map { units.area($0) } ?? na),
                Item(name: String(localized: "Ceiling height, approximate"), value: q.ceilingHeight.map { units.length($0) } ?? na),
            ]
            if let v = q.volume {
                list.append(Item(name: String(localized: "Volume, approximate"), value: units.volume(v)))
            } else if let e = q.volumeEstimate {
                list.append(Item(name: String(localized: "Volume estimate (floor × height), approximate"), value: units.volume(e)))
            } else {
                // Plan E4: the note stays English in the model (exports use it); it is looked up for the screen.
                let reason: String = NSLocalizedString(q.volumeNote ?? SpaceQuantities.openingsNote, comment: "")
                list.append(Item(name: String(localized: "Volume, approximate"), value: String(localized: "not available: \(reason)")))
            }
            return list
        }
    }
}

/// "Quantities" on the project page: a row of values; tap for the details.
struct QuantitiesSection: View {
    let quantities: ScanQuantities?
    let computing: Bool
    let units: UnitSystem
    @State private var showDetails = false

    private var isSpace: Bool {
        if case .some(.space) = quantities { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Quantities").font(.caption.weight(.semibold))
                if isSpace {
                    Text("approximate").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if quantities != nil {
                    Button("Details") { showDetails = true }.font(.caption)
                }
            }
            .padding(.horizontal)
            if let quantities {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(quantities.items(units)) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).font(.caption2).foregroundStyle(.secondary)
                                Text(item.value).font(.subheadline.weight(.semibold)).monospacedDigit()
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    .padding(.horizontal)
                }
                .onTapGesture { showDetails = true }
            } else if computing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Working out areas and volume…").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal)
            } else {
                Text("Not available for this scan.").font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            }
        }
        .padding(.bottom, 10)
        .sheet(isPresented: $showDetails) {
            if let quantities {
                QuantitiesSheet(quantities: quantities, units: units).presentationDetents([.medium, .large])
            }
        }
    }
}

/// Every quantity with how it was found, and (Room) each wall.
struct QuantitiesSheet: View {
    let quantities: ScanQuantities
    let units: UnitSystem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                switch quantities {
                case .room(let q): roomRows(q)
                case .space(let q): spaceRows(q)
                }
            }
            .navigationTitle("Quantities")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func value(_ v: Float?, _ format: (Float) -> String) -> String {
        v.map(format) ?? String(localized: "not available")
    }

    private func roomFooter(_ q: RoomQuantities) -> String {
        let base = String(localized: "From the room plan. Wall area is one face of each wall, less doors, windows and openings. Volume is floor area × ceiling height.")
        guard let note = q.floorNote else { return base }
        return NSLocalizedString(note, comment: "") + ". " + base
    }

    private func wallDetail(_ w: RoomQuantities.Wall) -> String {
        var text: String = units.length(w.length) + " × " + units.length(w.height)
        if w.openingCount == 1 { text += String(localized: " · 1 opening") }
        if w.openingCount > 1 { text += String(localized: " · \(w.openingCount) openings") }
        return text
    }

    @ViewBuilder private func roomRows(_ q: RoomQuantities) -> some View {
        Section {
            LabeledContent("Floor area", value: value(q.floorArea) { units.area($0) })
            LabeledContent("Wall area, net", value: units.area(q.wallNetArea))
            LabeledContent("Wall area, gross", value: units.area(q.wallGrossArea))
            LabeledContent("Doors, windows, openings", value: units.area(q.wallOpeningArea))
            LabeledContent("Ceiling height", value: value(q.ceilingHeight) { units.length($0) })
            LabeledContent("Volume", value: value(q.volume) { units.volume($0) })
        } footer: {
            Text(roomFooter(q))
        }
        if !q.walls.isEmpty {
            Section("Walls") {
                ForEach(Array(q.walls.enumerated()), id: \.offset) { i, w in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Wall \(i + 1)")
                            Text(wallDetail(w)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(units.area(w.netArea)).monospacedDigit()
                    }
                }
            }
        }
    }

    private func volumeText(_ q: SpaceQuantities) -> String {
        if let v = q.volume { return units.volume(v) }
        let reason: String = NSLocalizedString(q.volumeNote ?? SpaceQuantities.openingsNote, comment: "")
        return String(localized: "not available: \(reason)")
    }

    @ViewBuilder private func spaceRows(_ q: SpaceQuantities) -> some View {
        Section {
            LabeledContent("Floor area", value: value(q.floorArea) { units.area($0) })
            LabeledContent("Ceiling height", value: value(q.ceilingHeight) { units.length($0) })
            LabeledContent("Volume", value: volumeText(q))
            LabeledContent("Volume estimate", value: value(q.volumeEstimate) { units.volume($0) })
        } header: {
            Text("Approximate")
        } footer: {
            Text("All approximate, from the scanned surface. Floor area counts level surfaces within 15 cm of the floor, so floor hidden under furniture is left out. Volume is only measured when the scan is closed; the estimate is floor area × ceiling height.")
        }
        if let share = q.boundaryEdgeShare {
            Section {
                LabeledContent("Open edges", value: String(format: "%.1f %%", share * 100))
            } footer: {
                Text("Volume needs fewer than 2 % open edges.")
            }
        }
    }
}
