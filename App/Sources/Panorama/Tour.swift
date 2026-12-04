import SwiftUI
import ARKit
import simd

// A tour is a set of 360 panoramas ("stops") taken in one tracked session, so the app knows where each one is
// relative to the others. The viewer moves from stop to stop, like a street-level map of a floor.

struct TourStop: Codable, Identifiable {
    var id: Int
    /// Where the stop was taken (ARKit world, metres; y is up).
    var position: [Float]
    /// Extra turn about the vertical axis (radians), from corrections ARKit made after the stop was taken.
    var rotation: Float = 0
    /// The ARKit anchor left at the stop while capturing (used to pick up those corrections).
    var anchor: String?
    var photos = 0
    var stitched = false

    var folderName: String { String(format: "Stops/%02d", id) }
    var point: SIMD3<Float> { SIMD3(position[0], position[1], position[2]) }
    static let panoramaName = "pano.jpg"
}

/// The path walked from one stop to the next while capturing (camera positions about every 0.25 m, ARKit world,
/// metres). `from` and `to` are stop ids. The first and last points are the two stops' positions; the points in
/// between were moved along with the stops when ARKit corrected them at the end of capture (see `TourGraph.shift`).
struct TourLeg: Codable {
    var from: Int
    var to: Int
    var points: [[Float]]
}

struct Tour: Codable {
    var version = 1
    var stops: [TourStop] = []
    /// The walked paths between stops. Nil in tours made before paths were recorded.
    var legs: [TourLeg]?

    static func load(_ folder: URL) -> Tour? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(ProjectFile.tour)) else { return nil }
        return try? JSONDecoder().decode(Tour.self, from: data)
    }

    func save(_ folder: URL) {
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: folder.appendingPathComponent(ProjectFile.tour), options: .atomic)
        }
    }

    /// Settings switch: links follow the path walked while capturing (on by default). Off, every tour uses the
    /// old distance rule.
    static let pathLinksKey = "tourPathLinks"
    static var pathLinks: Bool { UserDefaults.standard.object(forKey: pathLinksKey) as? Bool ?? true }

    /// The stops you can step to from stop `i` (indices into `stops`). With walked paths: the stops walked to and
    /// from, plus close stops whose straight line follows the walked path. Without (older tours): the stops taken
    /// just before and after it, plus the nearest few others on the same level. See `TourGraph`.
    func links(of i: Int) -> [Int] {
        let positions: [SIMD3<Float>] = stops.map { $0.point }
        let usable: [Bool] = stops.map { $0.stitched }
        let graphLegs: [TourGraph.Leg] = Tour.pathLinks ? self.graphLegs() : []
        return TourGraph.links(of: i, positions: positions, usable: usable, legs: graphLegs)
    }

    /// The legs with stop ids turned into indices into `stops` (legs of stops no longer in the tour are dropped).
    func graphLegs() -> [TourGraph.Leg] {
        guard let legs, !legs.isEmpty else { return [] }
        var index: [Int: Int] = [:]
        for (k, stop) in stops.enumerated() { index[stop.id] = k }
        var out: [TourGraph.Leg] = []
        for leg in legs {
            guard let a = index[leg.from], let b = index[leg.to] else { continue }
            out.append(TourGraph.Leg(from: a, to: b, points: Tour.vectors(leg.points)))
        }
        return out
    }

    /// The walked paths seen from above (x, z), for the map.
    func mapPaths() -> [[SIMD2<Float>]] {
        (legs ?? []).map { leg in
            leg.points.compactMap { q -> SIMD2<Float>? in q.count >= 3 ? SIMD2<Float>(q[0], q[2]) : nil }
        }
    }

    /// Settings switch (plan B4): maps show one floor at a time and arrows to another floor say Up or Down (on by
    /// default). Off, every stop counts as floor 0, as before.
    static let floorsKey = "tourFloors"
    static var floorsOn: Bool { UserDefaults.standard.object(forKey: floorsKey) as? Bool ?? true }

    /// The floor of every stop (same order as `stops`), worked out from their heights (`TourGraph.floors`). Never
    /// stored, so it stays right after a stop is deleted or retaken. All 0 with the setting off.
    func floors() -> [Int] {
        guard Tour.floorsOn else { return [Int](repeating: 0, count: stops.count) }
        return TourGraph.floors(heights: stops.map { $0.point.y })
    }

    /// The floors of the two ends of every walked path, in the order of `mapPaths()`.
    func pathFloors(_ floors: [Int]) -> [SIMD2<Int>] {
        Tour.pathFloors(legs: legs ?? [], heights: stops.map { $0.point.y }, floors: floors)
    }

    /// A leg's first and last points are its two stops' positions, so each end's floor is that of the stop nearest
    /// to it in height among `heights` (whose floors are `floors`).
    static func pathFloors(legs: [TourLeg], heights: [Float], floors: [Int]) -> [SIMD2<Int>] {
        legs.map { leg -> SIMD2<Int> in
            let points = Tour.vectors(leg.points)
            guard let first = points.first, let last = points.last else { return SIMD2<Int>(0, 0) }
            let a = TourGraph.floor(ofHeight: first.y, heights: heights, floors: floors)
            let b = TourGraph.floor(ofHeight: last.y, heights: heights, floors: floors)
            return SIMD2<Int>(a, b)
        }
    }

    static func vectors(_ points: [[Float]]) -> [SIMD3<Float>] {
        points.compactMap { q -> SIMD3<Float>? in q.count >= 3 ? SIMD3<Float>(q[0], q[1], q[2]) : nil }
    }

    static func arrays(_ points: [SIMD3<Float>]) -> [[Float]] {
        points.map { [$0.x, $0.y, $0.z] }
    }
}

/// Stitches the stops of a tour.
enum TourBuilder {
    struct Outcome {
        var stitched = 0
        var failed = 0
    }

    /// Stitches every stop that isn't stitched yet (or all of them with `force`).
    static func stitchAll(folder: URL, force: Bool = false, progress: @escaping (Double, String) -> Void) async -> Outcome {
        await Task.detached(priority: .userInitiated) {
            var outcome = Outcome()
            guard var tour = Tour.load(folder) else { return outcome }
            ProcessingMonitor.begin()
            defer { ProcessingMonitor.end() }
            let todo = tour.stops.indices.filter { force || !tour.stops[$0].stitched }
            var log = ["Tour, stitched \(Date().formatted())"]
            var thumbnailDone = FileManager.default.fileExists(atPath: folder.appendingPathComponent(ProjectFile.thumbnail).path) && !force
            for (n, i) in todo.enumerated() {
                let stop = tour.stops[i]
                let dir = folder.appendingPathComponent(stop.folderName, isDirectory: true)
                let label = "Stop \(n + 1) of \(todo.count)"
                autoreleasepool {
                    do {
                        // Every stop is laid out on the same axes (the middle of the picture faces ARKit's -z),
                        // so directions match from one stop to the next.
                        let (image, result) = try PanoramaBuilder.stitch(
                            shots: dir, to: dir.appendingPathComponent(TourStop.panoramaName),
                            width: PanoramaBuilder.tourWidth, centreYaw: 0, refine: true) { f, s in
                                progress((Double(n) + f) / Double(todo.count), "\(label): \(s)")
                            }
                        if !thumbnailDone {
                            PanoramaBuilder.writeThumbnail(image, to: folder.appendingPathComponent(ProjectFile.thumbnail))
                            thumbnailDone = true
                        }
                        tour.stops[i].stitched = true
                        outcome.stitched += 1
                        log.append("stop \(stop.id): " + result.report.summary.replacingOccurrences(of: "\n", with: "; "))
                    } catch {
                        outcome.failed += 1
                        log.append("stop \(stop.id): failed, \(error.localizedDescription)")
                    }
                }
                tour.save(folder)
            }
            try? log.joined(separator: "\n").write(to: folder.appendingPathComponent("processing.txt"), atomically: true, encoding: .utf8)
            return outcome
        }.value
    }
}

/// A small top-down map of the stops. North is ARKit's -z, so a heading of 0 points up.
/// Plan B4: with stops on more than one floor it shows one floor at a time (`floor`, or the one picked with the
/// switch in its corner until `floor` changes). Stops and paths of other floors are drawn faint and can't be tapped;
/// a path joining two floors (stairs) is drawn on both, with a stairs mark at its end on the other floor. With one
/// floor it looks and behaves exactly as before.
struct TourMap: View {
    var points: [SIMD2<Float>]            // x, z of every stop
    var current: Int?
    var me: SIMD2<Float>?                 // where the camera is now (while capturing)
    var heading: Double?
    /// Walked paths (x, z), drawn as thin lines under the dots. Without any, a line joins the stops in order.
    var paths: [[SIMD2<Float>]] = []
    /// The floor of each stop (empty: all on one floor), and of the two ends of each path.
    var floors: [Int] = []
    var pathFloors: [SIMD2<Int>] = []
    /// The floor to show: the current stop's, or the phone's while capturing.
    var floor: Int = 0
    var onTap: ((Int) -> Void)?
    /// Holding a finger on a stop for half a second (the viewer offers Retake and Delete).
    var onLongPress: ((Int) -> Void)? = nil
    /// The touch in progress: where it started, a token for its long-press timer, and whether that fired.
    @State private var pressStart: CGPoint? = nil
    @State private var pressToken: UUID? = nil
    @State private var longFired = false
    /// A floor picked with the switch; cleared when `floor` changes (moving to a stop on another floor).
    @State private var chosenFloor: Int? = nil

    private struct Frame {
        var origin: SIMD2<Float>
        var scale: CGFloat
        var size: CGSize

        init(points: [SIMD2<Float>], size: CGSize) {
            var lo = points.first ?? .zero, hi = lo
            for p in points { lo = simd_min(lo, p); hi = simd_max(hi, p) }
            let span = max(hi.x - lo.x, hi.y - lo.y, 2)          // never zoom in closer than 2 m across
            origin = (lo + hi) / 2
            scale = (min(size.width, size.height) - 24) / CGFloat(span)
            self.size = size
        }

        func place(_ p: SIMD2<Float>) -> CGPoint {
            CGPoint(x: size.width / 2 + CGFloat(p.x - origin.x) * scale, y: size.height / 2 + CGFloat(p.y - origin.y) * scale)
        }
    }

    /// Everything the map must fit: the stops, the phone and the walked paths (of every floor, so the map keeps
    /// its scale when the floor changes).
    private var framePoints: [SIMD2<Float>] {
        var all: [SIMD2<Float>] = points
        if let me { all.append(me) }
        for line in paths { all.append(contentsOf: line) }
        return all
    }

    private var floorCount: Int { TourGraph.floorCount(floors) }
    private var shown: Int { min(max(0, chosenFloor ?? floor), floorCount - 1) }

    /// True when stop `i` is on the floor shown (always, with one floor).
    private func onShown(_ i: Int) -> Bool {
        guard floorCount > 1, floors.indices.contains(i) else { return true }
        return floors[i] == shown
    }

    private func legLook(_ k: Int) -> TourGraph.LegLook {
        guard floorCount > 1, pathFloors.indices.contains(k) else { return .plain }
        let f = pathFloors[k]
        return TourGraph.legLook(fromFloor: f.x, toFloor: f.y, shown: shown)
    }

    var body: some View {
        GeometryReader { geo in
            let frame = Frame(points: framePoints, size: geo.size)
            Canvas { ctx, _ in
                drawPaths(ctx, frame)
                // The phone (while capturing) is on `floor`; a stop on its own floor.
                let eye = me ?? current.flatMap { points.indices.contains($0) ? points[$0] : nil }
                let eyeShown: Bool = me != nil ? (floorCount <= 1 || shown == floor) : (current.map { onShown($0) } ?? false)
                if let eye, let heading, eyeShown {
                    let c = frame.place(eye)
                    var wedge = Path()
                    wedge.move(to: c)
                    wedge.addArc(center: c, radius: 22, startAngle: .radians(heading - .pi / 2 - 0.5),
                                 endAngle: .radians(heading - .pi / 2 + 0.5), clockwise: false)
                    wedge.closeSubpath()
                    ctx.fill(wedge, with: .color(.yellow.opacity(0.45)))
                }
                for (i, p) in points.enumerated() where !onShown(i) {
                    let c = frame.place(p)
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6)), with: .color(.white.opacity(0.22)))
                }
                for (i, p) in points.enumerated() where onShown(i) {
                    let c = frame.place(p)
                    let r: CGFloat = i == current ? 6 : 4
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                             with: .color(i == current ? .yellow : .white))
                }
                if let me {
                    let c = frame.place(me)
                    let ring: Color = eyeShown ? .yellow : .yellow.opacity(0.3)
                    ctx.stroke(Path(ellipseIn: CGRect(x: c.x - 6, y: c.y - 6, width: 12, height: 12)), with: .color(ring), lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
            .gesture(pressGesture(frame))
        }
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.25), lineWidth: 1))
        .overlay(alignment: .bottomLeading) {
            if floorCount > 1 { floorSwitch }
        }
        .onChange(of: floor) { _, _ in chosenFloor = nil }
    }

    /// The walked paths (or, without any, a line through the stops in order) of the floor shown.
    private func drawPaths(_ ctx: GraphicsContext, _ frame: Frame) {
        if paths.isEmpty {
            let own: [SIMD2<Float>] = points.indices.filter { onShown($0) }.map { points[$0] }
            guard own.count > 1 else { return }
            var path = Path()
            path.move(to: frame.place(own[0]))
            for p in own.dropFirst() { path.addLine(to: frame.place(p)) }
            ctx.stroke(path, with: .color(.white.opacity(0.35)), lineWidth: 1.5)
            return
        }
        var plain = Path()
        var faint = Path()
        var marks: [SIMD2<Float>] = []
        for (k, line) in paths.enumerated() where line.count > 1 {
            switch legLook(k) {
            case .plain:
                add(line, to: &plain, frame)
            case .otherFloor:
                add(line, to: &faint, frame)
            case .stairs(let atEnd):
                add(line, to: &plain, frame)
                marks.append(atEnd ? line[line.count - 1] : line[0])
            }
        }
        let style = StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round)
        if !faint.isEmpty { ctx.stroke(faint, with: .color(.white.opacity(0.12)), style: style) }
        ctx.stroke(plain, with: .color(.white.opacity(0.4)), style: style)
        for m in marks { drawStairs(ctx, at: frame.place(m)) }
    }

    private func add(_ line: [SIMD2<Float>], to path: inout Path, _ frame: Frame) {
        path.move(to: frame.place(line[0]))
        for p in line.dropFirst() { path.addLine(to: frame.place(p)) }
    }

    /// A small stairs badge where a path leads to another floor.
    private func drawStairs(_ ctx: GraphicsContext, at c: CGPoint) {
        let rect = CGRect(x: c.x - 8, y: c.y - 8, width: 16, height: 16)
        ctx.fill(Path(ellipseIn: rect), with: .color(.black.opacity(0.7)))
        ctx.stroke(Path(ellipseIn: rect), with: .color(.white.opacity(0.8)), lineWidth: 1)
        var symbol = ctx.resolve(Image(systemName: "stairs"))
        symbol.shading = .color(.white)
        ctx.draw(symbol, in: CGRect(x: c.x - 5.5, y: c.y - 5.5, width: 11, height: 11))
    }

    /// "Floor 1 of 2": picks the floor to look at.
    private var floorSwitch: some View {
        Menu {
            ForEach(0..<floorCount, id: \.self) { k in
                Button { chosenFloor = k == floor ? nil : k } label: {
                    if k == shown {
                        Label("Floor \(k + 1)", systemImage: "checkmark")
                    } else {
                        Text("Floor \(k + 1)")
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "stairs")
                Text("Floor \(shown + 1) of \(floorCount)")
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(.black.opacity(0.65), in: Capsule())
        }
        .padding(5)
        .accessibilityLabel("Floor \(shown + 1) of \(floorCount). Show another floor")
    }

    /// The stop nearest to a touch (within 28 points), if any.
    private func stop(near location: CGPoint, _ frame: Frame) -> Int? {
        var best = -1
        var bestDistance: CGFloat = 28
        for (i, p) in points.enumerated() where onShown(i) {
            let c = frame.place(p)
            let d = hypot(c.x - location.x, c.y - location.y)
            if d < bestDistance { bestDistance = d; best = i }
        }
        return best >= 0 ? best : nil
    }

    /// A tap jumps to a stop (`onTap`); holding still on one for half a second calls `onLongPress` instead.
    /// Built from one drag so the two never both fire. Main thread.
    private func pressGesture(_ frame: Frame) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                if pressStart == nil {
                    let start = g.startLocation
                    let token = UUID()
                    pressStart = start
                    pressToken = token
                    longFired = false
                    guard onLongPress != nil else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        guard pressToken == token, !longFired, let i = stop(near: start, frame) else { return }
                        longFired = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        onLongPress?(i)
                    }
                } else if let start = pressStart, hypot(g.location.x - start.x, g.location.y - start.y) > 12 {
                    pressToken = nil            // moved: not a long press
                }
            }
            .onEnded { g in
                let start = pressStart ?? g.startLocation
                let fired = longFired
                pressStart = nil
                pressToken = nil
                guard !fired, hypot(g.location.x - start.x, g.location.y - start.y) <= 12 else { return }
                if let onTap, let i = stop(near: start, frame) { onTap(i) }
            }
    }
}

// MARK: - Capture

struct TourCaptureView: View {
    private enum Phase { case walking, capturing, building }

    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: PanoramaCaptureModel
    @State private var tour = Tour()
    @State private var phase = Phase.walking
    @State private var quick = true
    @State private var nextID = 0
    @State private var currentID = 0
    @State private var progress = 0.0
    @State private var step = "Stitching"
    @State private var confirmCancel = false
    @State private var ending = false
    /// Kept as state: the screen that presents this one makes a new project value (with a new id) every time
    /// it redraws, and this capture must stay with the one it started with.
    @State private var project: ScanProject
    var onSaved: (ScanProject) -> Void

    init(project: ScanProject, onSaved: @escaping (ScanProject) -> Void) {
        _project = State(initialValue: project)
        self.onSaved = onSaved
        let stops = ProjectStore.folder(for: project.id).appendingPathComponent(ProjectFile.tourStops, isDirectory: true)
        _model = StateObject(wrappedValue: PanoramaCaptureModel(folder: stops))
    }

    private var folder: URL { store.folder(for: project) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if phase == .building {
                ProcessingView(progress: progress, title: step)
            } else {
                PanoARContainer(arView: model.arView).ignoresSafeArea()
                if phase == .capturing { PanoGuide.Reticle(model: model) }
                VStack(spacing: 10) {
                    HStack {
                        if phase == .capturing {
                            Button("Discard spot") { discardStop() }.buttonStyle(.bordered).tint(.white)
                        } else {
                            Button("Cancel") { if tour.stops.isEmpty { cancel() } else { confirmCancel = true } }
                                .buttonStyle(.bordered).tint(.white)
                        }
                        Spacer()
                        Text(phase == .capturing ? "\(model.shotsTaken) of \(model.targets.count)" : "\(tour.stops.count) stops")
                            .font(.footnote.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding()
                    HStack(spacing: 8) {
                        Text(message).font(.callout.weight(.semibold)).multilineTextAlignment(.center)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(warning ? AnyShapeStyle(.orange.opacity(0.9)) : AnyShapeStyle(.ultraThinMaterial),
                                        in: RoundedRectangle(cornerRadius: 14))
                        PanoGuide.TorchSwitch(model: model)
                    }
                    .padding(.horizontal)
                    if phase == .capturing {
                        HStack { SpotGuide(model: model); Spacer() }.padding(.horizontal)
                    }
                    if phase == .walking && !tour.stops.isEmpty {
                        HStack {
                            liveMap.frame(width: 130, height: 130)
                            Spacer()
                        }
                        .padding(.horizontal)
                    }
                    Spacer()
                    controls.padding(.bottom, 30)
                }
            }
        }
        .onAppear {
            // Saved straight away, so the stops already taken are kept even if the app is closed part-way.
            var p = project
            p.summary = "Tour · not finished"
            store.save(p)
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent(ProjectFile.tourStops, isDirectory: true),
                                                     withIntermediateDirectories: true)
            UIApplication.shared.isIdleTimerDisabled = true
            model.startIdle()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.stop()
        }
        .onChange(of: model.allDone) { _, done in
            if done && phase == .capturing { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { endStop() } }
        }
        .confirmationDialog("Discard this tour and its \(tour.stops.count) stops?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Discard tour", role: .destructive) { cancel() }
            Button("Keep capturing", role: .cancel) {}
        }
        .alert("Tour", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.errorMessage ?? "") }
    }

    /// The live map, one floor at a time: the floor of the stop nearest the phone in height.
    private var liveMap: some View {
        let floors = tour.floors()
        let heights: [Float] = tour.stops.map { $0.point.y }
        let phone: SIMD3<Float> = model.cameraPosition
        let shownFloor = TourGraph.floor(ofHeight: phone.y, heights: heights, floors: floors)
        let lines = livePaths
        var ends: [SIMD2<Int>] = tour.pathFloors(floors)
        if lines.count > ends.count, let first = model.walkedPath.first {
            // The leg being walked: from the last stop to the phone.
            let a = TourGraph.floor(ofHeight: first.y, heights: heights, floors: floors)
            ends.append(SIMD2<Int>(a, shownFloor))
        }
        let points: [SIMD2<Float>] = tour.stops.map { SIMD2<Float>($0.position[0], $0.position[2]) }
        return TourMap(points: points, current: nil, me: SIMD2<Float>(phone.x, phone.z), heading: model.cameraHeading,
                       paths: lines, floors: floors, pathFloors: ends, floor: shownFloor)
    }

    /// The legs walked so far plus the one being walked now (from the last stop to the phone).
    private var livePaths: [[SIMD2<Float>]] {
        var out = tour.mapPaths()
        let walked = model.walkedPath
        if !walked.isEmpty {
            var line: [SIMD2<Float>] = walked.map { SIMD2<Float>($0.x, $0.z) }
            line.append(SIMD2<Float>(model.cameraPosition.x, model.cameraPosition.z))
            out.append(line)
        }
        return out
    }

    private var warning: Bool {
        let usual: Bool = phase == .capturing ? (model.moved || model.tooFast) : !model.tracking
        return usual || PanoGuide.dark(model)
    }

    private var message: String {
        if phase == .capturing { return PanoGuide.message(model) }
        if PanoGuide.dark(model) { return PanoGuide.darkMessage }
        if !model.tracking { return "Move the phone around a little so it can work out where it is" }
        if tour.stops.isEmpty { return "Stand where you want the first 360, then tap Capture 360 here" }
        return "Walk to the next spot, then capture again. A stop every few steps, and one in each doorway, makes the tour easy to walk through."
    }

    @ViewBuilder private var controls: some View {
        if phase == .capturing {
            Button { endStop() } label: { Label("Done with this spot", systemImage: "checkmark.circle.fill").frame(maxWidth: 240) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(model.shotsTaken < 8 || ending)
        } else {
            VStack(spacing: 12) {
                Picker("Photos per stop", selection: $quick) {
                    Text("Quick · 20 photos").tag(true)
                    Text("Best · 30 photos").tag(false)
                }
                .pickerStyle(.segmented).frame(maxWidth: 320)
                Button { beginStop() } label: { Label("Capture 360 here", systemImage: "camera.fill").frame(maxWidth: 240) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!model.tracking)
                Button { finish() } label: { Label("Finish tour", systemImage: "flag.checkered").frame(maxWidth: 240) }
                    .buttonStyle(.bordered).tint(.white).controlSize(.large)
                    .disabled(tour.stops.isEmpty)
            }
            .padding(.horizontal)
        }
    }

    private func stopFolder(_ id: Int) -> URL {
        folder.appendingPathComponent(String(format: "%@/%02d", ProjectFile.tourStops, id), isDirectory: true)
    }

    private func beginStop() {
        currentID = nextID
        nextID += 1
        model.beginStop(folder: stopFolder(currentID),
                        targets: quick ? PanoramaCaptureModel.quickLayout() : PanoramaCaptureModel.layout())
        phase = .capturing
    }

    private func endStop() {
        guard phase == .capturing, !ending else { return }
        ending = true
        Task { @MainActor in
            // Let the last photo finish saving.
            for _ in 0..<50 where model.isSaving { try? await Task.sleep(nanoseconds: 100_000_000) }
            let photos = model.savedShots
            if photos >= 4, let end = model.endStop() {
                let here: SIMD3<Float> = end.position
                if let previous = tour.stops.last {
                    // The path walked from the previous stop to this one (stops discarded on the way are skipped).
                    var walked = model.takePath()
                    if walked.isEmpty { walked = [previous.point] }
                    walked.append(here)
                    var legs = tour.legs ?? []
                    legs.append(TourLeg(from: previous.id, to: currentID, points: Tour.arrays(walked)))
                    tour.legs = legs
                }
                tour.stops.append(TourStop(id: currentID, position: [here.x, here.y, here.z],
                                           anchor: end.anchor.uuidString, photos: photos))
                model.restartPath(at: here)
                tour.save(folder)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } else {
                _ = model.endStop()
                try? FileManager.default.removeItem(at: stopFolder(currentID))
            }
            ending = false
            phase = .walking
        }
    }

    private func discardStop() {
        guard !ending else { return }
        _ = model.endStop()
        try? FileManager.default.removeItem(at: stopFolder(currentID))
        phase = .walking
    }

    private func finish() {
        // ARKit may have corrected its map since the early stops were taken; the anchors left there moved with it.
        let anchors = model.anchorTransforms()
        var before: [Int: SIMD3<Float>] = [:]
        for stop in tour.stops { before[stop.id] = stop.point }
        for i in tour.stops.indices {
            guard let key = tour.stops[i].anchor, let id = UUID(uuidString: key), let m = anchors[id] else { continue }
            tour.stops[i].position = [m.columns.3.x, m.columns.3.y, m.columns.3.z]
            tour.stops[i].rotation = atan2(-m.columns.0.z, m.columns.0.x)
        }
        correctLegs(before: before)
        tour.save(folder)
        model.stop()
        phase = .building
        step = "Stitching"
        Task { @MainActor in
            let outcome = await TourBuilder.stitchAll(folder: folder) { f, s in
                Task { @MainActor in progress = f; step = s }
            }
            var p = project
            p.summary = outcome.failed == 0 ? "Tour · \(outcome.stitched) stops"
                                            : "Tour · \(outcome.stitched) stops (\(outcome.failed) not stitched)"
            store.save(p)
            onSaved(p)
            dismiss()
        }
    }

    /// The walked paths were recorded in the session's coordinates at the time; move each with its two stops
    /// (ends exactly onto the corrected stops, the middle by a blend of the two corrections).
    private func correctLegs(before: [Int: SIMD3<Float>]) {
        guard var legs = tour.legs, !legs.isEmpty else { return }
        var after: [Int: SIMD3<Float>] = [:]
        for stop in tour.stops { after[stop.id] = stop.point }
        for k in legs.indices {
            let leg = legs[k]
            guard let oldA = before[leg.from], let newA = after[leg.from],
                  let oldB = before[leg.to], let newB = after[leg.to] else { continue }
            let startShift: SIMD3<Float> = newA - oldA
            let endShift: SIMD3<Float> = newB - oldB
            let moved = TourGraph.shift(Tour.vectors(leg.points), startShift: startShift, endShift: endShift)
            legs[k].points = Tour.arrays(moved)
        }
        tour.legs = legs
    }

    private func cancel() {
        model.stop()
        store.delete(project)
        dismiss()
    }
}

// MARK: - Viewing

/// Holds the tour being viewed and moves between its stops.
final class TourNavigator: ObservableObject {
    let scene = PanoSceneController()
    @Published private(set) var tour = Tour()
    @Published private(set) var current = -1
    /// The tour's walked paths for the map (x, z), worked out once when the tour is opened.
    private(set) var paths: [[SIMD2<Float>]] = []
    /// Plan B4: the floor of every stop and of the two ends of every path, also worked out when it is opened.
    private(set) var floors: [Int] = []
    private(set) var pathFloors: [SIMD2<Int>] = []
    private var folder: URL?
    private var busy = false
    private var pushedSince: CFTimeInterval?
    private var lastMove: CFTimeInterval = 0

    init() {
        scene.stickMode = .walk
        scene.onTapMarker = { [weak self] index in self?.go(to: index) }
        scene.onStickMove = { [weak self] y in self?.stick(y) }
    }

    var hasPanoramas: Bool { tour.stops.contains { $0.stitched } }

    /// The floor of stop `index` (0 when unknown).
    func floor(of index: Int) -> Int {
        floors.indices.contains(index) ? floors[index] : 0
    }

    /// The folder of the tour being viewed, nil until `open`.
    var openFolder: URL? { folder }

    /// Loads (or reloads) the tour and shows stop `preferred` if it is stitched, else the first stitched stop.
    func open(_ folder: URL, at preferred: Int? = nil) {
        self.folder = folder
        let loaded = Tour.load(folder) ?? Tour()
        paths = loaded.mapPaths()
        floors = loaded.floors()
        pathFloors = loaded.pathFloors(floors)
        tour = loaded
        current = -1
        if let preferred, tour.stops.indices.contains(preferred), tour.stops[preferred].stitched {
            go(to: preferred, animated: false)
        } else if let first = tour.stops.firstIndex(where: { $0.stitched }) {
            go(to: first, animated: false)
        }
    }

    func panoramaURL(_ index: Int) -> URL? {
        guard let folder, tour.stops.indices.contains(index) else { return nil }
        return folder.appendingPathComponent(tour.stops[index].folderName, isDirectory: true)
            .appendingPathComponent(TourStop.panoramaName)
    }

    func go(to index: Int, animated: Bool = true) {
        guard !busy, index != current, tour.stops.indices.contains(index), tour.stops[index].stitched,
              let url = panoramaURL(index) else { return }
        busy = true
        let rotation = tour.stops[index].rotation
        DispatchQueue.global(qos: .userInitiated).async {
            let image = UIImage(contentsOfFile: url.path)
            DispatchQueue.main.async {
                self.busy = false
                guard let image else { return }
                self.scene.show(image, rotation: rotation, animated: animated && self.current >= 0)
                self.current = index
                self.lastMove = CACurrentMediaTime()
                let here = self.tour.stops[index].point
                let floor = self.floor(of: index)
                var marks: [PanoSceneController.Marker] = []
                for j in self.tour.links(of: index) {
                    let offset: SIMD3<Float> = self.tour.stops[j].point - here
                    let change: Int = self.floor(of: j) - floor
                    marks.append(PanoSceneController.Marker(id: j, offset: offset, floorChange: change))
                }
                self.scene.setMarkers(marks)
            }
        }
    }

    /// Joystick pushed forward or back: step to the stop that lies that way.
    private func stick(_ y: Float) {
        let now = CACurrentMediaTime()
        guard abs(y) > 0.55 else { pushedSince = nil; return }
        if pushedSince == nil { pushedSince = now }
        guard !busy, now - (pushedSince ?? now) > 0.12, now - lastMove > 0.9 else { return }
        let heading = scene.currentHeading + (y < 0 ? Double.pi : 0)
        if let next = neighbour(toward: heading) { go(to: next) }
    }

    /// The linked stop closest to the given direction, if one lies within about 55° of it.
    private func neighbour(toward heading: Double) -> Int? {
        guard tour.stops.indices.contains(current) else { return nil }
        let here = tour.stops[current].point
        var best: Int?
        var bestAngle = 55.0 * Double.pi / 180
        for j in tour.links(of: current) {
            let d = tour.stops[j].point - here
            var diff = Double(atan2(d.x, -d.z)) - heading
            while diff > Double.pi { diff -= 2 * Double.pi }
            while diff < -Double.pi { diff += 2 * Double.pi }
            if abs(diff) < bestAngle { bestAngle = abs(diff); best = j }
        }
        return best
    }
}

/// The map in the viewer: follows which way the viewer is looking.
private struct LiveTourMap: View {
    @ObservedObject var scene: PanoSceneController
    @ObservedObject var nav: TourNavigator
    var onLongPress: ((Int) -> Void)? = nil

    var body: some View {
        TourMap(points: nav.tour.stops.map { SIMD2($0.position[0], $0.position[2]) }, current: nav.current,
                me: nil, heading: scene.heading, paths: nav.paths, floors: nav.floors, pathFloors: nav.pathFloors,
                floor: nav.floor(of: nav.current), onTap: { nav.go(to: $0) }, onLongPress: onLongPress)
    }
}

struct TourDetailView: View {
    @EnvironmentObject private var store: ProjectStore
    let project: ScanProject
    @StateObject private var nav = TourNavigator()
    @State private var useMotion = false
    @State private var building = false
    @State private var progress = 0.0
    @State private var step = ""
    @State private var showReport = false
    @State private var showInfo = false
    /// The stop (index) whose Retake / Delete choice is showing, after a long press on the map.
    @State private var stopActions: Int? = nil
    /// The stop (index) waiting for the user to confirm its deletion.
    @State private var deleteStop: Int? = nil
    @State private var retake: RetakeRequest? = nil
    @State private var note: String? = nil
    @State private var showExport = false

    private struct RetakeRequest: Identifiable {
        var id: Int            // the stop's id
        var number: Int        // shown to the user (1-based position in the tour)
    }

    private var current: ScanProject { store.projects.first { $0.id == project.id } ?? project }

    var body: some View {
        withStopEditing(viewer)
    }

    /// The Retake / Delete dialogs and the retake screen, kept out of `viewer` so neither expression gets long.
    private func withStopEditing<V: View>(_ content: V) -> some View {
        content
            .confirmationDialog(stopActions.map { "Stop \($0 + 1)" } ?? "Stop",
                                isPresented: Binding(get: { stopActions != nil }, set: { if !$0 { stopActions = nil } }),
                                titleVisibility: .visible, presenting: stopActions) { index in
                Button("Retake") { requestRetake(index) }
                if nav.tour.stops.count > 1 {
                    Button("Delete", role: .destructive) {
                        // Let this dialog close before the confirmation opens.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { requestDelete(index) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(nav.tour.stops.count > 1 ? "Take this stop's 360 again, or remove it from the tour."
                                              : "This is the tour's only stop. To remove it, delete the whole tour from the home screen.")
            }
            .confirmationDialog(deleteStop.map { "Delete stop \($0 + 1)?" } ?? "Delete stop?",
                                isPresented: Binding(get: { deleteStop != nil }, set: { if !$0 { deleteStop = nil } }),
                                titleVisibility: .visible, presenting: deleteStop) { index in
                Button("Delete stop", role: .destructive) { performDelete(index) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Its photos and panorama are removed for good. The path walked through it is kept, so the stops on either side stay linked.")
            }
            .fullScreenCover(item: $retake) { request in
                TourRetakeView(folder: store.folder(for: project), stopID: request.id, stopNumber: request.number) { replaced in
                    guard replaced else { return }
                    let folder = store.folder(for: project)
                    let tour = Tour.load(folder)
                    nav.open(folder, at: tour?.stops.firstIndex { $0.id == request.id })
                    updateSummary(tour)
                }
            }
            .alert("Tour", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(note ?? "") }
            .sheet(isPresented: $showExport) {
                ExportView(project: current, sectionHeight: 1.2).environmentObject(store)
            }

    }

    private var viewer: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if building {
                ProcessingView(progress: progress, title: step)
            } else if nav.hasPanoramas {
                PanoSceneView(controller: nav.scene).ignoresSafeArea(edges: .bottom)
                    .overlay(alignment: .topTrailing) {
                        LiveTourMap(scene: nav.scene, nav: nav, onLongPress: { stopActions = $0 })
                            .frame(width: 130, height: 130).padding(12)
                    }
                    .overlay(alignment: .bottomLeading) {
                        VStack(alignment: .leading, spacing: 4) {
                            stopMenu
                            Text("Push the stick forward to walk, or tap an arrow on the floor").font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(10).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .frame(maxWidth: 190, alignment: .leading)
                        .padding(.leading, 14).padding(.bottom, 40)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        JoystickView { nav.scene.setStick($0) }.padding(.trailing, 22).padding(.bottom, 36)
                    }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "figure.walk").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text(nav.tour.stops.isEmpty ? "This tour has no stops." : "This tour's \(nav.tour.stops.count) stops haven't been stitched yet.")
                        .foregroundStyle(.secondary)
                    if !nav.tour.stops.isEmpty {
                        Button { Task { await stitch(force: false) } } label: { Label("Stitch now", systemImage: "wand.and.stars") }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .navigationTitle(current.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if nav.hasPanoramas && !building {
                    Button { useMotion.toggle() } label: {
                        Image(systemName: useMotion ? "iphone.gen3.radiowaves.left.and.right" : "hand.draw")
                    }
                    .accessibilityLabel(useMotion ? "Look around by dragging" : "Look around by moving the phone")
                    if let url = nav.panoramaURL(nav.current) {
                        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                    }
                }
                Menu {
                    Button { Task { await stitch(force: false) } } label: { Label("Stitch missing stops", systemImage: "wand.and.stars") }
                    Button { Task { await stitch(force: true) } } label: { Label("Stitch everything again", systemImage: "arrow.triangle.2.circlepath") }
                    Button { showReport = true } label: { Label("Processing details", systemImage: "info.circle") }
                    if nav.hasPanoramas {
                        Button { showExport = true } label: { Label("Share as web page", systemImage: "globe") }
                    }
                    ProjectInfoMenuItem { showInfo = true }
                } label: { Image(systemName: "ellipsis.circle") }
                .disabled(building)
            }
        }
        .sheet(isPresented: $showInfo) { ProjectInfoSheet(projectID: project.id).environmentObject(store) }
        // Opened once: coming back from a retake must not jump to the first stop.
        .task { if nav.openFolder == nil { nav.open(store.folder(for: project)) } }
        .onChange(of: useMotion) { _, on in nav.scene.setMotion(on) }
        .onDisappear { nav.scene.stop() }
        .sheet(isPresented: $showReport) {
            NavigationStack {
                ScrollView {
                    Text((try? String(contentsOf: store.url("processing.txt", in: project), encoding: .utf8)) ?? "No details yet.")
                        .font(.footnote.monospaced()).frame(maxWidth: .infinity, alignment: .leading).padding()
                }
                .navigationTitle("Processing details").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showReport = false } } }
            }
        }
    }

    /// "Stop N of M" as a menu button, for the stop being viewed (a long press on a small map dot is hard to hit).
    private var stopMenu: some View {
        Menu {
            Button { requestRetake(nav.current) } label: { Label("Retake this stop", systemImage: "camera.rotate") }
            if nav.tour.stops.count > 1 {
                Button(role: .destructive) { requestDelete(nav.current) } label: { Label("Delete this stop", systemImage: "trash") }
            } else {
                Button {} label: { Label("Only stop: delete the tour from the home screen", systemImage: "trash.slash") }
                    .disabled(true)
            }
        } label: {
            HStack(spacing: 5) {
                Text("Stop \(nav.current + 1) of \(nav.tour.stops.count)").font(.footnote.weight(.semibold))
                Image(systemName: "ellipsis.circle").font(.footnote.weight(.semibold))
            }
            .foregroundStyle(.primary)
        }
        .accessibilityLabel("Stop \(nav.current + 1) of \(nav.tour.stops.count), retake or delete")
    }

    private func requestRetake(_ index: Int) {
        guard nav.tour.stops.indices.contains(index) else { return }
        retake = RetakeRequest(id: nav.tour.stops[index].id, number: index + 1)
    }

    private func requestDelete(_ index: Int) {
        guard nav.tour.stops.indices.contains(index) else { return }
        guard nav.tour.stops.count > 1 else {
            note = "This is the tour's only stop. To remove it, delete the whole tour from the home screen."
            return
        }
        deleteStop = index
    }

    /// Deletes the stop at `index` and moves the view to a linked neighbour (or the first stop) if it was showing.
    private func performDelete(_ index: Int) {
        let before = nav.tour
        guard before.stops.indices.contains(index) else { return }
        let folder = store.folder(for: project)
        let id = before.stops[index].id
        // Where to look afterwards, by stop id (indices shift when a stop is removed).
        var keepID: Int?
        if index == nav.current {
            keepID = before.links(of: index).first.map { before.stops[$0].id }
        } else if before.stops.indices.contains(nav.current) {
            keepID = before.stops[nav.current].id
        }
        let wasFirstStitched = before.stops.firstIndex { $0.stitched } == index
        do {
            let after = try TourEditor.deleteStop(id, folder: folder)
            nav.open(folder, at: keepID.flatMap { k in after.stops.firstIndex { $0.id == k } })
            updateSummary(after)
            if wasFirstStitched { Task { await TourEditor.refreshThumbnail(folder: folder) } }
        } catch {
            note = "Couldn't delete the stop: \(error.localizedDescription)"
        }
    }

    private func updateSummary(_ tour: Tour?) {
        guard let tour else { return }
        let stitched = tour.stops.filter { $0.stitched }.count
        let missing = tour.stops.count - stitched
        var p = current
        p.summary = missing == 0 ? "Tour · \(stitched) stops" : "Tour · \(stitched) stops (\(missing) not stitched)"
        store.save(p)
    }

    private func stitch(force: Bool) async {
        building = true
        step = "Stitching"
        progress = 0
        let folder = store.folder(for: project)
        let outcome = await TourBuilder.stitchAll(folder: folder, force: force) { f, s in
            Task { @MainActor in progress = f; step = s }
        }
        var p = current
        let total = (Tour.load(folder)?.stops.filter { $0.stitched }.count) ?? outcome.stitched
        p.summary = outcome.failed == 0 ? "Tour · \(total) stops" : "Tour · \(total) stops (\(outcome.failed) not stitched)"
        store.save(p)
        building = false
        nav.open(folder)
    }
}
