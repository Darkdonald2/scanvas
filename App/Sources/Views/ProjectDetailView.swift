import SwiftUI
import SceneKit

struct ProjectDetailView: View {
    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("units") private var unitsRaw = UnitSystem.metric.rawValue
    let project: ScanProject

    enum Tab: String, CaseIterable { case model = "3D", plan = "Plan" }
    enum Shading: String, CaseIterable { case colour = "Colour", classes = "Surfaces", wire = "Wireframe" }

    @State private var tab: Tab = .model
    @State private var shading: Shading = .colour
    @State private var plan: PlanModel?
    @State private var mesh: MeshData?
    @State private var textured: TexturedMesh?
    @State private var scene: SCNScene?
    @State private var section: [(SIMD2<Float>, SIMD2<Float>)] = []
    @State private var sectionHeight: Double = 1.2
    @State private var viewMode: ViewMode = .inside
    @State private var floorY: Float = 0
    @State private var move: SIMD2<Float> = .zero
    @State private var lift: Float = 0
    @State private var resetToken = 0
    @StateObject private var measure = MeasureSession()
    @State private var showExport = false
    @State private var showRawTransfer = false
    @State private var renaming = false
    @State private var showInfo = false
    @State private var newName = ""
    @State private var confirmDelete = false
    @State private var loading = true
    @State private var processingInfo: String?
    /// Plan D2 quantities, worked out off the main thread once per load and kept while the page is open.
    @State private var quantities: ScanQuantities?
    @State private var quantitiesComputing = false
    @State private var quantitiesToken = 0

    private var units: UnitSystem { UnitSystem(rawValue: unitsRaw) ?? .metric }
    private var current: ScanProject { store.projects.first { $0.id == project.id } ?? project }

    var body: some View {
        VStack(spacing: 0) {
            if project.kind != .object {
                Picker("View", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }
                    .pickerStyle(.segmented).padding(.horizontal).padding(.bottom, 8)
            }
            ZStack(alignment: .bottom) {
                if loading {
                    ProgressView("Loading…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if tab == .model, let scene {
                    SceneViewer(scene: scene, mode: project.kind == .object ? .outside : viewMode, floorY: floorY,
                                measuring: measure.measuring, move: move, lift: lift, resetToken: resetToken,
                                onMeasure: { _ in }, heightMode: measure.heightMode, overlays: measure.overlays(units),
                                focus: measure.focus, onEvent: { measure.handle($0) },
                                planCeiling: project.kind == .room ? plan?.ceilingHeight : nil)
                    modelOverlay
                } else if tab == .plan {
                    FloorPlanView(drawing: PlanDrawing(plan: project.kind == .room ? plan : nil, section: section, title: current.name, units: units))
                    if project.kind == .space { sectionControl }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            stats
            if project.kind == .room || project.kind == .space {
                QuantitiesSection(quantities: quantities, computing: quantitiesComputing || loading, units: units)
            }
        }
        .navigationTitle(current.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showExport = true } label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .disabled(loading)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if store.has("processing.txt", in: current) {
                        Button {
                            processingInfo = (try? String(contentsOf: store.url("processing.txt", in: current), encoding: .utf8)) ?? ""
                        } label: { Label("Processing details", systemImage: "info.circle") }
                    }
                    if RawPackage.exists(for: current) {
                        Button { showRawTransfer = true } label: { Label("Send to computer", systemImage: "desktopcomputer") }
                    }
                    ProjectInfoMenuItem { showInfo = true }
                    Button { newName = current.name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .sheet(isPresented: $showRawTransfer, onDismiss: { Task { await load() } }) { RawTransferView(project: current) }
        .sheet(isPresented: $measure.showList) {
            MeasurementsSheet(session: measure, units: units).presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showExport) {
            ExportView(project: current, sectionHeight: Float(sectionHeight)).environmentObject(store)
        }
        .sheet(isPresented: $showInfo) { ProjectInfoSheet(projectID: project.id).environmentObject(store) }
        .alert("Rename scan", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") { store.rename(current, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this scan?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { store.delete(current); dismiss() }
        }
        .alert("Processing details", isPresented: Binding(get: { processingInfo != nil }, set: { if !$0 { processingInfo = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(processingInfo ?? "") }
        .task { await load() }
        .onChange(of: shading) { _, _ in rebuildScene() }
        .onChange(of: tab) { _, t in if t == .plan && project.kind == .space && section.isEmpty { recomputeSection() } }
    }

    // MARK: Overlays

    private var modelOverlay: some View {
        VStack(spacing: 8) {
            if project.kind != .object {
                HStack {
                    Picker("View", selection: $viewMode) {
                        ForEach(ViewMode.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented).frame(maxWidth: 200)
                    Button { resetToken += 1 } label: {
                        Image(systemName: "arrow.counterclockwise").padding(8).background(Color(white: 0.2), in: Circle())
                    }
                    .foregroundStyle(.white)
                }
                Text(viewMode == .inside ? "Drag to look · left stick walks · right stick rises or sinks" : "Drag to orbit · walls nearest you turn see-through")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if viewMode == .inside {
                    HStack(alignment: .bottom) {
                        Joystick(value: $move)
                        Spacer()
                        LiftStick(value: $lift)
                    }
                }
            }
            if measure.measuring {
                MeasureStatusBar(session: measure, units: units)
            }
            HStack {
                if project.kind != .object {
                    Picker("Shading", selection: $shading) {
                        ForEach(Shading.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented).frame(maxWidth: 260)
                }
                Spacer()
                MeasureButtons(session: measure)
            }
        }
        .padding(12)
    }

    private var sectionControl: some View {
        VStack(spacing: 4) {
            Text("Section height " + units.length(Float(sectionHeight))).font(.caption.weight(.semibold))
            Slider(value: $sectionHeight, in: 0.2...3.0, step: 0.05, onEditingChanged: { editing in
                if !editing { recomputeSection() }
            })
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(12)
    }

    private var stats: some View {
        let items: [(String, String)] = statItems
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.0).font(.caption2).foregroundStyle(.secondary)
                        Text(item.1).font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding()
        }
    }

    private var statItems: [(String, String)] {
        if let plan, project.kind == .room {
            return [("Floor area", units.area(plan.floorArea)), ("Ceiling", units.length(plan.ceilingHeight)),
                    ("Wall length", units.length(plan.wallLength)), ("Walls", "\(plan.walls.count)"),
                    ("Doors", "\(plan.doors.count)"), ("Windows", "\(plan.windows.count)"), ("Objects", "\(plan.objects.count)")]
        }
        if let mesh {
            let size = mesh.bounds.max - mesh.bounds.min
            return [("Width", units.length(size.x)), ("Depth", units.length(size.z)), ("Height", units.length(size.y)),
                    ("Triangles", mesh.triangleCount.formatted()), ("Vertices", mesh.vertexCount.formatted())]
        }
        return []
    }

    // MARK: Loading

    private func load() async {
        let folder = store.folder(for: project)
        let kind = project.kind
        let result: (PlanModel?, MeshData?, TexturedMesh?) = await Task.detached(priority: .userInitiated) {
            let plan = (try? Data(contentsOf: folder.appendingPathComponent(ProjectFile.plan)))
                .flatMap { try? JSONDecoder().decode(PlanModel.self, from: $0) }
            var mesh: MeshData?
            if kind == .room {
                mesh = plan.map { PlanMesher.combined($0) }
            } else {
                mesh = try? MeshData(contentsOf: folder.appendingPathComponent(ProjectFile.mesh))
            }
            let textured = try? TexturedMesh(contentsOf: folder.appendingPathComponent(ProjectFile.textured))
            return (plan, mesh, textured)
        }.value
        textured = result.2
        plan = result.0
        mesh = result.1
        if project.kind == .space, let m = result.1 { floorY = m.floorHeight }
        if project.kind == .object { viewMode = .outside }
        measure.load(from: folder.appendingPathComponent(ProjectFile.measurements))
        rebuildScene()
        loading = false
        computeQuantities()
    }

    /// Works out the quantities in the background so opening a large scan is not held up. Main thread.
    private func computeQuantities() {
        let kind = project.kind
        guard kind == .room || kind == .space else { return }
        let plan = self.plan, mesh = self.mesh, textured = self.textured
        quantitiesToken += 1
        let token = quantitiesToken
        quantitiesComputing = true
        Task.detached(priority: .utility) {
            let q = ScanQuantities.compute(kind: kind, plan: plan, mesh: mesh, textured: textured)
            await MainActor.run {
                guard token == quantitiesToken else { return }
                quantities = q
                quantitiesComputing = false
            }
        }
    }

    private func rebuildScene() {
        let folder = store.folder(for: project)
        if project.kind == .object, let s = try? SCNScene(url: folder.appendingPathComponent(ProjectFile.model), options: nil) {
            scene = s
            return
        }
        if let plan, project.kind == .room {
            scene = SceneExport.roomScene(plan, wireframe: shading == .wire,
                                          recolour: shading == .classes ? { recolour($1, name: $0) } : nil)
            return
        }
        if shading == .colour, let textured {
            scene = SceneExport.texturedScene(textured, folder: folder, wireframe: false, dollhouse: true)
            return
        }
        guard var m = mesh else { return }
        // Keep the viewer smooth on very large scans; exports always use full detail.
        if m.triangleCount > 1_500_000 { m = m.simplified(cell: 0.03) }
        if shading == .classes { m = m.colouredByClass() }
        scene = SceneExport.scene(parts: [("Scan", m)], wireframe: shading == .wire, dollhouse: true)
    }

    private func recolour(_ m: MeshData, name: String) -> MeshData {
        var out = m
        let c: SIMD3<UInt8>
        switch name {
        case "Walls": c = MeshClass.wall.color
        case "Floor": c = MeshClass.floor.color
        case "Doors": c = MeshClass.door.color
        case "Windows": c = MeshClass.window.color
        default: c = MeshClass.table.color
        }
        out.colors = Array(repeating: c, count: m.vertexCount)
        return out
    }

    private func recomputeSection() {
        guard let mesh else { return }
        let h = Float(sectionHeight)
        Task.detached(priority: .userInitiated) {
            let segs = mesh.section(atHeight: h, floor: mesh.floorHeight)
            await MainActor.run { section = segs }
        }
    }
}
