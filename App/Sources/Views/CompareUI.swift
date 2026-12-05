import SwiftUI
import SceneKit

// Plan F3: compare two Space scans. The page's scan is the second scan (coloured by change); the one picked is the
// first (the reference). The logic is in Process/ScanCompare.swift. Nothing is written into either scan's mesh;
// only a small compare-<first scan id>.json is saved in the second scan's folder so reopening skips the search.

enum CompareText {
    static let explanation = String(localized: "Shows where the second scan's surfaces differ from the first by more than a few centimetres. LiDAR accuracy is about 1 to 2 cm, so small differences are not meaningful.")
    static let handHint = String(localized: "Pick points you can find again exactly: corners of the room, of doors, windows or furniture. Spread them out.")
}

/// ⋯ menu hookup on a Space scan's page: the picker sheet, then the compare screen.
struct CompareHookup: ViewModifier {
    @EnvironmentObject private var store: ProjectStore
    let project: ScanProject
    @Binding var showPicker: Bool
    @State private var picked: ScanProject?
    @State private var comparing: ScanProject?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showPicker, onDismiss: {
                // Opened after the sheet has gone, so the two presentations don't overlap.
                if let p = picked {
                    picked = nil
                    comparing = p
                }
            }) {
                ComparePickerSheet(current: project) { picked = $0 }.environmentObject(store)
            }
            .fullScreenCover(item: $comparing) { first in
                CompareView(first: first, second: project)
            }
    }
}

/// The list of other Space scans that have a mesh.
struct ComparePickerSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    let current: ScanProject
    let onPick: (ScanProject) -> Void

    private var candidates: [ScanProject] {
        store.projects.filter { p in
            p.kind == .space && p.id != current.id && store.has(ProjectFile.mesh, in: p)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(candidates) { p in
                        Button {
                            onPick(p)
                            dismiss()
                        } label: { row(p) }
                    }
                } header: {
                    Text("First scan (the reference)")
                } footer: {
                    Text("\u{201C}\(current.name)\u{201D} is coloured where it differs from the scan you pick. \(CompareText.explanation)")
                }
            }
            .overlay {
                if candidates.isEmpty {
                    ContentUnavailableView("No other Space scans", systemImage: "cube.transparent",
                                           description: Text("Scan the same place again with Space, then compare the two here."))
                }
            }
            .navigationTitle("Compare with")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private func row(_ p: ScanProject) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Color(white: 0.15)
                if let img = UIImage(contentsOfFile: store.url(ProjectFile.thumbnail, in: p).path) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: p.kind.symbol).foregroundStyle(.secondary)
                }
            }
            .frame(width: 64, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(p.created.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                if let folder = p.folder, !folder.isEmpty {
                    Label(folder, systemImage: "folder").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if store.has(SavedComparison.fileName(other: p.id), in: current) {
                Text("Compared before").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Model

/// Loads both meshes, aligns, classifies and builds the scenes. Heavy work runs on a background thread; every
/// published property is set on the main thread, and only when its value changes.
@MainActor
final class CompareModel: ObservableObject {
    enum Phase: Equatable {
        case working
        case result
        /// Hand alignment: tapping points on the first scan, then on the second.
        case pickFirst
        case pickSecond
        case failed(String)
    }

    @Published private(set) var phase: Phase = .working
    @Published private(set) var status = String(localized: "Loading the scans")
    @Published private(set) var progress: Double = 0
    @Published private(set) var result: AlignmentResult?
    @Published private(set) var changes: ChangeMap?
    /// The second scan coloured by change, with the first scan as a hidden faint node.
    @Published private(set) var scene: SCNScene?
    /// Plain (own colours) scenes for tapping points.
    @Published private(set) var firstPlain: SCNScene?
    @Published private(set) var secondPlain: SCNScene?
    @Published private(set) var pointsFirst: [SIMD3<Float>] = []
    @Published private(set) var pointsSecond: [SIMD3<Float>] = []
    /// Why hand alignment was started (automatic result uncertain or failed), shown above the steps.
    @Published private(set) var handReason: String?
    @Published var showFirst = false {
        didSet { overlayNode?.isHidden = !showFirst }
    }

    let first: ScanProject
    let second: ScanProject
    private(set) var floorSecond: Float = 0
    private(set) var floorFirst: Float = 0
    private var meshFirst: MeshData?
    private var meshSecond: MeshData?
    private var comparison: ScanComparison?
    private var overlayNode: SCNNode?
    private var autoResult: AlignmentResult?
    private var started = false
    private var closed = false
    private var job = 0

    init(first: ScanProject, second: ScanProject) {
        self.first = first
        self.second = second
    }

    private var savedURL: URL {
        ProjectStore.folder(for: second.id).appendingPathComponent(SavedComparison.fileName(other: first.id))
    }

    // MARK: Main-thread setters

    private func set(phase p: Phase) { if phase != p { phase = p } }
    private func set(status s: String) { if status != s { status = s } }
    private func set(progress v: Double) {
        let r = (v * 100).rounded() / 100
        if progress != r { progress = r }
    }

    /// Progress from a background thread.
    nonisolated private func report(_ job: Int, _ value: Double, _ text: String) {
        Task { @MainActor [weak self] in
            guard let self, self.job == job else { return }
            self.set(progress: value)
            self.set(status: text)
        }
    }

    func close() {
        closed = true
        job += 1
    }

    // MARK: Start

    func start() {
        guard !started else { return }
        started = true
        job += 1
        let token = job
        let urlA = ProjectStore.folder(for: first.id).appendingPathComponent(ProjectFile.mesh)
        let urlB = ProjectStore.folder(for: second.id).appendingPathComponent(ProjectFile.mesh)
        let saved = SavedComparison.load(savedURL)?.matrix
        set(phase: .working)
        set(status: String(localized: "Loading the scans"))
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let a = try? MeshData(contentsOf: urlA), let b = try? MeshData(contentsOf: urlB) else {
                await self?.fail(token, String(localized: "One of the scans could not be read."))
                return
            }
            self?.report(token, 0.05, String(localized: "Preparing"))
            guard let cmp = ScanComparison(positionsA: a.positions, indicesA: a.indices,
                                           positionsB: b.positions, indicesB: b.indices) else {
                await self?.fail(token, String(localized: "One of the scans has too little surface to compare."))
                return
            }
            // The viewer keeps large scans smooth the same way the scan page does.
            let shownA = a.triangleCount > 1_500_000 ? a.simplified(cell: 0.03) : a
            let shownB = b.triangleCount > 1_500_000 ? b.simplified(cell: 0.03) : b
            let floorA = shownA.floorHeight
            let floorB = shownB.floorHeight
            var result: AlignmentResult?
            if let saved {
                self?.report(token, 0.2, String(localized: "Using the saved alignment"))
                let r = cmp.alignFrom(saved, method: .saved)
                if r.verdict == .good { result = r }
            }
            if result == nil {
                result = cmp.alignAutomatically { value, text in self?.report(token, 0.1 + 0.6 * value, text) }
            }
            guard let aligned = result else { return }
            await self?.loaded(token, cmp: cmp, a: shownA, b: shownB, floorA: floorA, floorB: floorB, result: aligned)
        }
    }

    private func fail(_ token: Int, _ message: String) {
        guard token == job else { return }
        set(phase: .failed(message))
    }

    private func loaded(_ token: Int, cmp: ScanComparison, a: MeshData, b: MeshData, floorA: Float, floorB: Float,
                        result: AlignmentResult) {
        guard token == job else { return }
        comparison = cmp
        meshFirst = a
        meshSecond = b
        floorFirst = floorA
        floorSecond = floorB
        if result.method == .automatic { autoResult = result }
        switch result.verdict {
        case .good:
            classify(result)
        case .uncertain, .failed:
            // Ask for points rather than show a result that may be wrong; "Use the automatic result" stays available
            // when there is one.
            beginHand(reason: result.reason)
        }
    }

    // MARK: Classify and show

    private func classify(_ r: AlignmentResult) {
        guard let cmp = comparison, let b = meshSecond, let a = meshFirst else { return }
        job += 1
        let token = job
        set(phase: .working)
        set(status: String(localized: "Measuring differences"))
        let saveURL = savedURL
        let firstID = first.id
        Task.detached(priority: .userInitiated) { [weak self] in
            let map = cmp.changes(positionsB: b.positions, indicesB: b.indices, transform: r.transform) { value in
                self?.report(token, 0.7 + 0.25 * value, String(localized: "Measuring differences"))
            }
            if r.verdict == .good {
                let record = SavedComparison(otherID: firstID, result: r, changes: map)
                try? record.save(to: saveURL)
            }
            await self?.show(token, r, map, a: a, b: b)
        }
    }

    private func show(_ token: Int, _ r: AlignmentResult, _ map: ChangeMap, a: MeshData, b: MeshData) {
        guard token == job, !closed else { return }
        var coloured = b
        coloured.colors = map.colours()
        let s = SceneExport.scene(parts: [("Scan", coloured)], dollhouse: true)
        // The first scan, moved into the second's coordinates, plain grey and faint; hidden until switched on.
        var plain = a
        plain.colors = []
        let node = SCNNode(geometry: SceneExport.geometry(plain))
        node.name = "First scan"
        node.simdTransform = r.transform.inverse
        node.opacity = 0.3
        node.isHidden = !showFirst
        s.rootNode.addChildNode(node)
        overlayNode = node
        result = r
        changes = map
        scene = s
        if handReason != nil { handReason = nil }
        // The plain scenes for tapping points are rebuilt if needed; free their memory meanwhile.
        if firstPlain != nil { firstPlain = nil }
        if secondPlain != nil { secondPlain = nil }
        set(progress: 1)
        set(phase: .result)
    }

    // MARK: Hand alignment

    func beginHand(reason: String?) {
        guard let a = meshFirst, let b = meshSecond else { return }
        if handReason != reason { handReason = reason }
        if !pointsFirst.isEmpty { pointsFirst = [] }
        if !pointsSecond.isEmpty { pointsSecond = [] }
        if firstPlain == nil { firstPlain = SceneExport.scene(parts: [("Scan", a)], dollhouse: true) }
        if secondPlain == nil { secondPlain = SceneExport.scene(parts: [("Scan", b)], dollhouse: true) }
        set(phase: .pickFirst)
    }

    var canUseAutomatic: Bool { autoResult.map { $0.verdict != .failed } ?? false }

    func useAutomatic() {
        guard let r = autoResult else { return }
        classify(r)
    }

    func tapped(_ p: SIMD3<Float>) {
        switch phase {
        case .pickFirst:
            if pointsFirst.count < 3 { pointsFirst.append(p) }
        case .pickSecond:
            if pointsSecond.count < 3 { pointsSecond.append(p) }
        default:
            break
        }
    }

    func undo() {
        switch phase {
        case .pickFirst:
            if !pointsFirst.isEmpty { pointsFirst.removeLast() }
        case .pickSecond:
            if !pointsSecond.isEmpty { pointsSecond.removeLast() } else { set(phase: .pickFirst) }
        default:
            break
        }
    }

    func next() {
        guard phase == .pickFirst, pointsFirst.count == 3 else { return }
        set(phase: .pickSecond)
    }

    func alignByHand() {
        guard let cmp = comparison, pointsFirst.count == 3, pointsSecond.count == 3 else { return }
        job += 1
        let token = job
        let pa = pointsFirst, pb = pointsSecond
        set(phase: .working)
        set(status: String(localized: "Lining up from your points"))
        set(progress: 0.3)
        Task.detached(priority: .userInitiated) { [weak self] in
            let r = cmp.alignManually(pointsA: pa, pointsB: pb)
            await self?.handDone(token, r)
        }
    }

    private func handDone(_ token: Int, _ r: AlignmentResult) {
        guard token == job else { return }
        if r.verdict == .failed {
            pointsSecond = []
            handReason = r.reason
            set(phase: .pickSecond)
            return
        }
        classify(r)
    }

    func alignAutomaticallyAgain() {
        guard let cmp = comparison else { return }
        job += 1
        let token = job
        set(phase: .working)
        set(status: String(localized: "Lining up"))
        try? FileManager.default.removeItem(at: savedURL)
        Task.detached(priority: .userInitiated) { [weak self] in
            let r = cmp.alignAutomatically { value, text in self?.report(token, 0.7 * value, text) }
            await self?.loadedAgain(token, r)
        }
    }

    private func loadedAgain(_ token: Int, _ r: AlignmentResult) {
        guard token == job else { return }
        autoResult = r
        if r.verdict == .good { classify(r) } else { beginHand(reason: r.reason) }
    }

    /// Numbered, coloured markers for the points tapped so far.
    func pins(_ points: [SIMD3<Float>]) -> [NotePin] {
        points.enumerated().map { i, p in
            NotePin(id: ComparePins.ids[i % 3], position: p, number: i + 1, colour: ComparePins.colours[i % 3])
        }
    }
}

/// The three hand-alignment markers: fixed ids (so the viewer redraws, not re-creates, them) and colours.
enum ComparePins {
    static let ids: [UUID] = [UUID(), UUID(), UUID()]
    static let colours: [SIMD3<Float>] = [SIMD3<Float>(0.95, 0.3, 0.3), SIMD3<Float>(0.3, 0.75, 0.35), SIMD3<Float>(0.3, 0.55, 0.95)]
}

// MARK: - Screen

struct CompareView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("units") private var unitsRaw = UnitSystem.metric.rawValue
    @StateObject private var model: CompareModel
    @State private var resetToken = 0

    init(first: ScanProject, second: ScanProject) {
        _model = StateObject(wrappedValue: CompareModel(first: first, second: second))
    }

    private var units: UnitSystem { UnitSystem(rawValue: unitsRaw) ?? .metric }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Compare")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            model.close()
                            dismiss()
                        }
                    }
                    if model.phase == .result {
                        ToolbarItem(placement: .primaryAction) {
                            Menu {
                                Button { model.beginHand(reason: nil) } label: { Label("Align by hand", systemImage: "hand.tap") }
                                Button { model.alignAutomaticallyAgain() } label: { Label("Align automatically again", systemImage: "arrow.triangle.2.circlepath") }
                            } label: { Image(systemName: "ellipsis.circle") }
                        }
                    }
                }
        }
        .task { model.start() }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .working:
            VStack(spacing: 14) {
                ProgressView(value: model.progress).frame(maxWidth: 260)
                Text(model.status).font(.subheadline)
                Text("\u{201C}\(model.second.name)\u{201D} against \u{201C}\(model.first.name)\u{201D}")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                Text(message).multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .result:
            resultView
        case .pickFirst, .pickSecond:
            pickView
        }
    }

    // MARK: Result

    @ViewBuilder private var resultView: some View {
        VStack(spacing: 0) {
            if let r = model.result { verdictCard(r) }
            ZStack(alignment: .bottom) {
                if let scene = model.scene {
                    SceneViewer(scene: scene, mode: .outside, floorY: model.floorSecond, measuring: false,
                                resetToken: resetToken, onMeasure: { _ in })
                }
                legend.padding(10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            details
        }
    }

    private func verdictCard(_ r: AlignmentResult) -> some View {
        let tint: Color = r.verdict == .good ? .green : (r.verdict == .uncertain ? .orange : .red)
        let title: String
        switch r.verdict {
        case .good: title = String(localized: "Lined up")
        case .uncertain: title = String(localized: "Lined up, but not certain")
        case .failed: title = String(localized: "Could not line up")
        }
        let how: String
        switch r.method {
        case .automatic: how = String(localized: "automatically")
        case .manual: how = String(localized: "from your points")
        case .saved: how = String(localized: "from the saved alignment")
        }
        let pct2 = Int((r.fit.within2 * 100).rounded())
        let pct5 = Int((r.fit.within5 * 100).rounded())
        let rmsText = units.length(r.fit.rms)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle().fill(tint).frame(width: 10, height: 10)
                Text(title).font(.subheadline.weight(.semibold))
                Text("(\(how))").font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            Text("Of the second scan, \(pct2)% lies within 2 cm of the first and \(pct5)% within 5 cm; typical gap \(rmsText).")
                .font(.caption)
            if r.verdict != .good {
                Text(r.reason).font(.caption).foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal).padding(.bottom, 6)
    }

    private var legend: some View {
        let areas = model.changes?.areas ?? [0, 0, 0, 0]
        let labels: [String] = [String(localized: "Under 2 cm"), String(localized: "2 to 5 cm"), String(localized: "Over 5 cm"),
                                String(localized: "Not in the first scan")]
        return HStack(spacing: 8) {
            ForEach(0..<4, id: \.self) { i in
                let c = ChangeClass.allCases[i].rgb
                VStack(spacing: 2) {
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color(red: Double(c.x) / 255, green: Double(c.y) / 255, blue: Double(c.z) / 255))
                            .frame(width: 12, height: 12)
                        Text(labels[i]).font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    Text(units.area(areas[i])).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("Show the first scan (faint)", isOn: $model.showFirst).font(.subheadline)
                Button { resetToken += 1 } label: {
                    Image(systemName: "arrow.counterclockwise").padding(8).background(Color(white: 0.2), in: Circle())
                }
                .foregroundStyle(.white)
                .accessibilityLabel("Reset the view")
            }
            if let c = model.changes {
                Text("Surfaces of the first scan with nothing of the second within 5 cm, where the second scan reached: \(units.area(c.removedArea)) (removed, moved, or not scanned again).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(CompareText.explanation).font(.caption2).foregroundStyle(.secondary)
            Text("Second scan (coloured): \u{201C}\(model.second.name)\u{201D}. First scan: \u{201C}\(model.first.name)\u{201D}. Nothing in either scan is changed.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding()
    }

    // MARK: Hand alignment

    @ViewBuilder private var pickView: some View {
        let onFirst = model.phase == .pickFirst
        let points = onFirst ? model.pointsFirst : model.pointsSecond
        let scene = onFirst ? model.firstPlain : model.secondPlain
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if let reason = model.handReason {
                    Text(reason).font(.caption).foregroundStyle(.orange)
                }
                Text(onFirst ? "Step 1 of 2: on the first scan (\u{201C}\(model.first.name)\u{201D}), tap 3 points."
                             : "Step 2 of 2: on the second scan (\u{201C}\(model.second.name)\u{201D}), tap the same 3 points in the same order.")
                    .font(.subheadline.weight(.semibold))
                Text(onFirst ? CompareText.handHint : String(localized: "Point 1 here is point 1 there, and so on. Drag to turn the model."))
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    ForEach(0..<3, id: \.self) { i in
                        let c = ComparePins.colours[i]
                        HStack(spacing: 4) {
                            Circle().fill(Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z)))
                                .frame(width: 12, height: 12)
                                .opacity(i < points.count ? 1 : 0.3)
                            Text("\(i + 1)").font(.caption.weight(.semibold))
                        }
                    }
                    Spacer()
                    Text("\(points.count) of 3").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal).padding(.bottom, 8)
            ZStack {
                if let scene {
                    SceneViewer(scene: scene, mode: .outside, floorY: onFirst ? model.floorFirst : model.floorSecond,
                                measuring: false, resetToken: resetToken, onMeasure: { _ in },
                                notes: NoteLayer(pins: model.pins(points), adding: points.count < 3,
                                                 onAdd: { p, _ in model.tapped(p) }, onOpen: { _ in }))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 12) {
                Button { model.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .buttonStyle(.bordered)
                    .disabled(onFirst && points.isEmpty)
                if model.canUseAutomatic {
                    Button("Use automatic") { model.useAutomatic() }.buttonStyle(.bordered)
                }
                Spacer()
                if onFirst {
                    Button("Next") { model.next() }
                        .buttonStyle(.borderedProminent)
                        .disabled(points.count < 3)
                } else {
                    Button("Line up") { model.alignByHand() }
                        .buttonStyle(.borderedProminent)
                        .disabled(points.count < 3)
                }
            }
            .padding()
        }
    }
}
