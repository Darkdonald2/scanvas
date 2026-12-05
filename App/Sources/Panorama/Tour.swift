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

    /// Settings switch (plan B5): save ARKit's world map at the end of a tour capture and use it to find the place
    /// again when adding stops (on by default). Off, adding stops always uses "I'm here".
    static let worldMapKey = "tourWorldMap"
    static var worldMapOn: Bool { UserDefaults.standard.object(forKey: worldMapKey) as? Bool ?? true }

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
                let label = String(localized: "Stop \(n + 1) of \(todo.count)")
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
        // Plan E4: map geometry, touches and the floor switch's corner stay as they are in a right-to-left language.
        .environment(\.layoutDirection, .leftToRight)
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
    /// `finding` and `locating` only when adding stops to an existing tour (plan B5).
    private enum Phase { case finding, locating, walking, capturing, building }

    /// Plan B5: adding stops to an existing tour. `stopID` is the stop offered first for "I'm here" (the one being
    /// viewed); the person can pick another.
    struct Extend {
        var stopID: Int?
    }

    /// The existing stop the person stood on for "I'm here", in the new session's coordinates. An ARKit anchor is
    /// left there, so ARKit's later corrections to the session move it with the new stops (see `finish`).
    private struct Reference {
        var stopID: Int
        var raw: SIMD3<Float>
        var faced: Float
        var anchor: UUID
    }

    /// A leg walked in this session, kept in the session's coordinates until `finish` (`index` is its place in
    /// `tour.legs`, which meanwhile holds it converted to tour coordinates).
    private struct RawLeg {
        var index: Int
        var from: Int
        var to: Int
        var points: [SIMD3<Float>]
    }

    /// Lines and their floors for the live map.
    private struct MapPaths {
        var lines: [[SIMD2<Float>]] = []
        var floors: [SIMD2<Int>] = []
    }

    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: PanoramaCaptureModel
    @State private var tour = Tour()
    @State private var phase = Phase.walking
    @State private var quick = true
    @State private var nextID = 0
    @State private var currentID = 0
    @State private var progress = 0.0
    @State private var step = String(localized: "Stitching")
    @State private var confirmCancel = false
    @State private var ending = false
    /// Set while finish() saves the world map, before stitching starts.
    @State private var saving = false
    /// Session coordinates → tour coordinates. Identity for a new tour (the session's coordinates are the tour's).
    @State private var align = TourGraph.Alignment.identity
    /// Plan B5: the stops the tour had before this session (never moved), and the tour as it was (put back on cancel).
    @State private var existingIDs: Set<Int> = []
    @State private var original: Tour? = nil
    /// Where each stop taken in this session was taken, in the session's own coordinates.
    @State private var rawPositions: [Int: SIMD3<Float>] = [:]
    @State private var rawLegs: [RawLeg] = []
    @State private var lastNewID: Int? = nil
    @State private var reference: Reference? = nil
    /// The stop picked for "I'm here", its panorama's middle, and whether that finished loading.
    @State private var refID: Int? = nil
    @State private var refImage: UIImage? = nil
    @State private var refLoaded = false
    /// True when ARKit found its place in the saved world map (no "I'm here" was needed).
    @State private var relocalised = false
    @State private var findToken: UUID? = nil
    /// Kept as state: the screen that presents this one makes a new project value (with a new id) every time
    /// it redraws, and this capture must stay with the one it started with.
    @State private var project: ScanProject
    private let extend: Extend?
    var onSaved: (ScanProject) -> Void

    init(project: ScanProject, extending: Extend? = nil, onSaved: @escaping (ScanProject) -> Void) {
        _project = State(initialValue: project)
        self.extend = extending
        self.onSaved = onSaved
        let stops = ProjectStore.folder(for: project.id).appendingPathComponent(ProjectFile.tourStops, isDirectory: true)
        _model = StateObject(wrappedValue: PanoramaCaptureModel(folder: stops))
    }

    private var folder: URL { store.folder(for: project) }
    private var adding: Bool { extend != nil }
    private var newCount: Int { rawPositions.count }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if phase == .building {
                ProcessingView(progress: progress, title: step)
            } else {
                PanoARContainer(arView: model.arView).ignoresSafeArea()
                if phase == .capturing { PanoGuide.Reticle(model: model) }
                if phase == .locating { TourFacingCard.crosshair }
                VStack(spacing: 10) {
                    HStack {
                        if phase == .capturing {
                            Button("Discard spot") { discardStop() }.buttonStyle(.bordered).tint(.white)
                        } else {
                            Button("Cancel") { askCancel() }
                                .buttonStyle(.bordered).tint(.white)
                                .disabled(saving)
                        }
                        Spacer()
                        Text(counter)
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
                    if phase == .locating {
                        locatingCard.padding(.horizontal)
                    }
                    if phase != .capturing && !tour.stops.isEmpty {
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
            UIApplication.shared.isIdleTimerDisabled = true
            if adding {
                startAdding()
                return
            }
            // Saved straight away, so the stops already taken are kept even if the app is closed part-way.
            var p = project
            p.summary = "Tour · not finished"
            store.save(p)
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent(ProjectFile.tourStops, isDirectory: true),
                                                     withIntermediateDirectories: true)
            model.startIdle()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            findToken = nil
            model.stop()
        }
        .onChange(of: model.allDone) { _, done in
            if done && phase == .capturing { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { endStop() } }
        }
        .confirmationDialog(cancelQuestion, isPresented: $confirmCancel, titleVisibility: .visible) {
            Button(adding ? "Discard new stops" : "Discard tour", role: .destructive) { cancel() }
            Button("Keep capturing", role: .cancel) {}
        }
        .alert("Tour", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.errorMessage ?? "") }
    }

    private var counter: String {
        if phase == .capturing { return String(localized: "\(model.shotsTaken) of \(model.targets.count)") }
        if adding { return String(localized: "\(tour.stops.count) stops · \(newCount) new") }
        return String(localized: "\(tour.stops.count) stops")
    }

    private var cancelQuestion: String {
        adding ? String(localized: "Discard the \(newCount) new stops? The tour goes back to how it was.") : String(localized: "Discard this tour and its \(tour.stops.count) stops?")
    }

    /// The live map: the tour in tour coordinates, the phone converted into them, one floor at a time.
    private var liveMap: some View {
        let floors = tour.floors()
        let heights: [Float] = tour.stops.map { $0.point.y }
        let phone: SIMD3<Float> = align.apply(model.cameraPosition)
        let walking = phase == .walking
        let refIndex: Int? = refID.flatMap { id in tour.stops.firstIndex { $0.id == id } }
        let shownFloor: Int = walking ? TourGraph.floor(ofHeight: phone.y, heights: heights, floors: floors)
                                      : (refIndex.map { floors[$0] } ?? 0)
        let heading: Double? = walking ? Double(align.tourHeading(sessionHeading: Float(model.cameraHeading))) : nil
        let paths = livePaths(floors: floors, heights: heights)
        let points: [SIMD2<Float>] = tour.stops.map { SIMD2<Float>($0.position[0], $0.position[2]) }
        let me: SIMD2<Float>? = walking ? SIMD2<Float>(phone.x, phone.z) : nil
        var tap: ((Int) -> Void)? = nil
        if phase == .locating { tap = { i in chooseReference(i) } }
        return TourMap(points: points, current: phase == .locating ? refIndex : nil, me: me, heading: heading,
                       paths: paths.lines, floors: floors, pathFloors: paths.floors, floor: shownFloor, onTap: tap)
    }

    /// The legs walked so far plus the one being walked now (from the last stop to the phone), in tour coordinates.
    private func livePaths(floors: [Int], heights: [Float]) -> MapPaths {
        var out = MapPaths(lines: tour.mapPaths(), floors: tour.pathFloors(floors))
        let walked = model.walkedPath
        guard phase == .walking, !walked.isEmpty else { return out }
        let phone: SIMD3<Float> = align.apply(model.cameraPosition)
        var line: [SIMD2<Float>] = walked.map { q -> SIMD2<Float> in
            let t: SIMD3<Float> = align.apply(q)
            return SIMD2<Float>(t.x, t.z)
        }
        line.append(SIMD2<Float>(phone.x, phone.z))
        let start: SIMD3<Float> = align.apply(walked[0])
        let a = TourGraph.floor(ofHeight: start.y, heights: heights, floors: floors)
        let b = TourGraph.floor(ofHeight: phone.y, heights: heights, floors: floors)
        out.lines.append(line)
        out.floors.append(SIMD2<Int>(a, b))
        return out
    }

    private var warning: Bool {
        let usual: Bool = phase == .capturing ? (model.moved || model.tooFast) : (!model.tracking && phase != .finding)
        return usual || PanoGuide.dark(model)
    }

    private var message: String {
        if phase == .capturing { return PanoGuide.message(model) }
        if saving { return String(localized: "Finishing…") }
        if PanoGuide.dark(model) { return PanoGuide.darkMessage }
        if phase == .finding {
            return String(localized: "Looking for where you were when this tour was captured. Point the phone at a part of it you captured before.")
        }
        if !model.tracking { return String(localized: "Move the phone around a little so it can work out where it is") }
        if phase == .locating { return locatingMessage }
        if adding && newCount == 0 {
            if relocalised {
                return String(localized: "Found where you are from the last capture. Check the ring on the map is where you stand, then walk to the first new spot and capture.")
            }
            return String(localized: "Walk to the first new spot, then capture. The way you walk from the stop you stood on links the new stops to the tour.")
        }
        if tour.stops.isEmpty { return String(localized: "Stand where you want the first 360, then tap Capture 360 here") }
        return String(localized: "Walk to the next spot, then capture again. A stop every few steps, and one in each doorway, makes the tour easy to walk through.")
    }

    private var refNumber: Int {
        guard let refID, let i = tour.stops.firstIndex(where: { $0.id == refID }) else { return 0 }
        return i + 1
    }

    private var locatingMessage: String {
        if refImage == nil && refLoaded {
            return String(localized: "Stand exactly where stop \(refNumber) was taken, facing the way you faced the first time, then tap I'm here.")
        }
        return String(localized: "Stand exactly where stop \(refNumber) was taken and point the phone so the cross sits on the same thing as the cross in the picture. Then tap I'm here.")
    }

    /// The facing step (shared with Retake), with a choice of stop.
    private var locatingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Menu {
                ForEach(Array(tour.stops.enumerated()), id: \.element.id) { item in
                    Button("Stop \(item.offset + 1)") { chooseReference(item.offset) }
                }
            } label: {
                HStack(spacing: 4) {
                    Text("Stand on stop \(refNumber)")
                    Image(systemName: "chevron.up.chevron.down")
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
            }
            TourFacingCard(image: refImage, loaded: refLoaded, title: "Face this way",
                           detail: "Hold the phone where you held it for that stop's 360. Where you stand and which way you face fix where every new stop goes.",
                           note: "Accuracy depends on this: standing 20 cm off the old spot moves the new stops 20 cm, and facing a little to one side turns them around it.")
        }
    }

    @ViewBuilder private var controls: some View {
        if phase == .capturing {
            Button { endStop() } label: { Label("Done with this spot", systemImage: "checkmark.circle.fill").frame(maxWidth: 240) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(model.shotsTaken < 8 || ending)
        } else if phase == .finding {
            VStack(spacing: 12) {
                ProgressView().tint(.white)
                Button { placeByHand(resetSession: true) } label: { Text("Place me by hand instead").frame(maxWidth: 240) }
                    .buttonStyle(.bordered).tint(.white).controlSize(.large)
            }
        } else if phase == .locating {
            Button { iAmHere() } label: { Label("I'm here", systemImage: "mappin.and.ellipse").frame(maxWidth: 240) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!model.tracking || refID == nil)
        } else {
            VStack(spacing: 12) {
                Picker("Photos per stop", selection: $quick) {
                    Text("Quick · 20 photos").tag(true)
                    Text("Best · 30 photos").tag(false)
                }
                .pickerStyle(.segmented).frame(maxWidth: 320)
                Button { beginStop() } label: { Label("Capture 360 here", systemImage: "camera.fill").frame(maxWidth: 240) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!model.tracking || saving)
                Button { finish() } label: { Label(adding ? "Finish adding" : "Finish tour", systemImage: "flag.checkered").frame(maxWidth: 240) }
                    .buttonStyle(.bordered).tint(.white).controlSize(.large)
                    .disabled((adding ? newCount == 0 : tour.stops.isEmpty) || saving)
                if adding && relocalised && newCount == 0 {
                    Button("Wrong place? Use I'm here instead") { placeByHand(resetSession: false) }
                        .font(.footnote).tint(.white)
                }
            }
            .padding(.horizontal)
        }
    }

    private func stopFolder(_ id: Int) -> URL {
        folder.appendingPathComponent(String(format: "%@/%02d", ProjectFile.tourStops, id), isDirectory: true)
    }

    // MARK: Adding to an existing tour (plan B5)

    private func startAdding() {
        guard let loaded = Tour.load(folder), !loaded.stops.isEmpty else {
            model.errorMessage = String(localized: "The tour file couldn't be read, so no stops can be added. Tap Cancel.")
            phase = .locating
            return
        }
        tour = loaded
        original = loaded
        existingIDs = Set(loaded.stops.map { $0.id })
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(ProjectFile.tourStops).path)) ?? []
        nextID = TourGraph.nextStopID(ids: loaded.stops.map { $0.id }, folderNames: names)
        let wanted: TourStop? = loaded.stops.first { $0.id == extend?.stopID && $0.stitched }
        let anyStitched: TourStop? = loaded.stops.first { $0.stitched }
        refID = (wanted ?? anyStitched ?? loaded.stops[0]).id
        loadReference()
        if Tour.worldMapOn, let saved = TourWorldMap.load(folder: folder) {
            // The map's coordinates relate to the tour's by the alignment saved with it (identity for a map saved
            // at the end of the tour's first capture).
            align = saved.alignment
            phase = .finding
            model.startIdle(worldMap: saved.map)
            watchRelocalisation()
        } else {
            phase = .locating
            model.startIdle()
        }
    }

    /// Waits up to 10 s for ARKit to place itself in the saved world map. It reports "relocalizing" until it has,
    /// then normal tracking; normal tracking after "relocalizing" means the session now uses the map's coordinates.
    /// Otherwise the person places themselves by hand.
    private func watchRelocalisation() {
        let token = UUID()
        findToken = token
        Task { @MainActor in
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard findToken == token, phase == .finding else { return }
                if model.sawRelocalizing && model.tracking {
                    relocalisedHere()
                    return
                }
            }
            guard findToken == token, phase == .finding else { return }
            placeByHand(resetSession: true)
        }
    }

    private func relocalisedHere() {
        findToken = nil
        relocalised = true
        reference = nil
        if let frame = model.arView.session.currentFrame {
            let t = frame.camera.transform
            model.restartPath(at: SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z))
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        phase = .walking
    }

    /// The manual way. `resetSession`: start a fresh session (one still trying to relocalise never tracks normally).
    private func placeByHand(resetSession: Bool) {
        findToken = nil
        relocalised = false
        if resetSession {
            align = .identity
            model.startIdle()
        }
        phase = .locating
    }

    private func chooseReference(_ index: Int) {
        guard tour.stops.indices.contains(index) else { return }
        let id = tour.stops[index].id
        guard id != refID else { return }
        refID = id
        loadReference()
    }

    private func loadReference() {
        guard let id = refID else { return }
        refImage = nil
        refLoaded = false
        let url = stopFolder(id).appendingPathComponent(TourStop.panoramaName)
        Task.detached(priority: .userInitiated) {
            let image = TourEditor.centreView(of: url)
            await MainActor.run {
                guard refID == id else { return }
                refImage = image
                refLoaded = true
            }
        }
    }

    /// "I'm here": the phone is where stop `refID`'s phone was, facing the middle of its panorama. That fixes the
    /// session → tour alignment (`TourGraph.alignment`).
    private func iAmHere() {
        guard let id = refID, let stop = tour.stops.first(where: { $0.id == id }) else { return }
        guard let frame = model.arView.session.currentFrame, case .normal = frame.camera.trackingState,
              let heading = model.currentHeading() else {
            model.errorMessage = String(localized: "Hold the phone upright, pointing at the view in the picture, then tap I'm here.")
            return
        }
        let t = frame.camera.transform
        let phone = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let faced = Float(heading)
        align = TourGraph.alignment(stopPosition: stop.point, stopRotation: stop.rotation, phonePosition: phone, faced: faced)
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(phone.x, phone.y, phone.z, 1)
        let anchor = ARAnchor(name: "scanvas-stop", transform: m)
        model.arView.session.add(anchor: anchor)
        reference = Reference(stopID: id, raw: phone, faced: faced, anchor: anchor.identifier)
        model.restartPath(at: phone)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        phase = .walking
    }

    // MARK: Stops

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
                // Kept in session coordinates (`rawPositions`, `rawLegs`) and saved converted to tour coordinates.
                let raw: SIMD3<Float> = end.position
                let here: SIMD3<Float> = align.apply(raw)
                addLeg(to: currentID, raw: raw, here: here)
                let rotation = align.tourRotation(sessionRotation: 0)
                tour.stops.append(TourStop(id: currentID, position: [here.x, here.y, here.z], rotation: rotation,
                                           anchor: end.anchor.uuidString, photos: photos))
                rawPositions[currentID] = raw
                lastNewID = currentID
                model.restartPath(at: raw)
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

    /// Records the leg walked to the stop just taken (`raw`: its session position; `here`: in tour coordinates).
    private func addLeg(to id: Int, raw: SIMD3<Float>, here: SIMD3<Float>) {
        var walked = model.takePath()
        let from: Int
        var points: [SIMD3<Float>]
        if let previous = lastNewID, let previousRaw = rawPositions[previous] {
            // The path walked from the previous stop to this one (stops discarded on the way are skipped).
            if walked.isEmpty { walked = [previousRaw] }
            from = previous
            points = walked
        } else {
            // The first stop of this session. A new tour has nothing before it. When adding, the leg starts at the
            // last existing stop the walk passed: normally the one stood on for "I'm here" (the path's first point).
            guard !existingIDs.isEmpty, !walked.isEmpty else { return }
            let existing: [TourStop] = tour.stops.filter { existingIDs.contains($0.id) }
            let tourPath: [SIMD3<Float>] = walked.map { align.apply($0) }
            guard let passed = TourGraph.lastStopPassed(path: tourPath, stops: existing.map { $0.point }) else { return }
            let start = existing[passed.stop]
            from = start.id
            points = [align.inverse().apply(start.point)]
            points.append(contentsOf: walked[passed.at...])
        }
        points.append(raw)
        var legs = tour.legs ?? []
        rawLegs.append(RawLeg(index: legs.count, from: from, to: id, points: points))
        let startPoint: SIMD3<Float>? = tour.stops.first { $0.id == from }?.point
        let placed = tourPoints(points, with: align, from: startPoint, to: here)
        legs.append(TourLeg(from: from, to: id, points: Tour.arrays(placed)))
        tour.legs = legs
    }

    /// Session points in tour coordinates, with the ends put exactly on the two stops.
    private func tourPoints(_ raw: [SIMD3<Float>], with a: TourGraph.Alignment, from start: SIMD3<Float>?, to end: SIMD3<Float>?) -> [SIMD3<Float>] {
        var out: [SIMD3<Float>] = raw.map { a.apply($0) }
        guard !out.isEmpty else { return out }
        if let start { out[0] = start }
        if let end { out[out.count - 1] = end }
        return out
    }

    private func discardStop() {
        guard !ending else { return }
        _ = model.endStop()
        try? FileManager.default.removeItem(at: stopFolder(currentID))
        phase = .walking
    }

    private func finish() {
        guard !saving, phase == .walking else { return }
        // ARKit may have corrected its map since the early stops were taken; the anchors left there moved with it.
        // Corrections are applied in the session's coordinates first, then everything is turned into the tour's.
        // Stops that were in the tour before this session are never moved.
        let anchors = model.anchorTransforms()
        var final = align
        var raws: [Int: SIMD3<Float>] = rawPositions
        var corrected: [Int: SIMD3<Float>] = [:]
        if let ref = reference, let m = anchors[ref.anchor], let stop = tour.stops.first(where: { $0.id == ref.stopID }) {
            // The "I'm here" spot moved with ARKit's corrections too: align from where it is now. Its anchor's turn
            // phi turns the direction faced the same way (session heading h is now h - phi).
            let moved = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
            let phi = atan2(-m.columns.0.z, m.columns.0.x)
            let faced = TourGraph.wrap(ref.faced - phi)
            final = TourGraph.alignment(stopPosition: stop.point, stopRotation: stop.rotation, phonePosition: moved, faced: faced)
            raws[ref.stopID] = ref.raw
            corrected[ref.stopID] = moved
        }
        for i in tour.stops.indices {
            let id = tour.stops[i].id
            guard !existingIDs.contains(id), let raw = rawPositions[id] else { continue }
            var p: SIMD3<Float> = raw
            var phi: Float = 0
            if let key = tour.stops[i].anchor, let uuid = UUID(uuidString: key), let m = anchors[uuid] {
                p = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
                phi = atan2(-m.columns.0.z, m.columns.0.x)
            }
            corrected[id] = p
            let q: SIMD3<Float> = final.apply(p)
            tour.stops[i].position = [q.x, q.y, q.z]
            tour.stops[i].rotation = final.tourRotation(sessionRotation: phi)
        }
        correctLegs(raw: raws, corrected: corrected, alignment: final)
        align = final
        tour.save(folder)
        saving = true
        let mapAlignment = final
        Task { @MainActor in
            // Plan B5: the world map, taken while the session still runs. It never holds up or fails the tour.
            var mapNote = ""
            if Tour.worldMapOn {
                step = String(localized: "Saving the map for adding stops later")
                mapNote = await TourWorldMap.save(from: model.arView.session, alignment: mapAlignment, folder: folder)
            }
            model.stop()
            phase = .building
            step = String(localized: "Stitching")
            let outcome = await TourBuilder.stitchAll(folder: folder) { f, s in
                Task { @MainActor in progress = f; step = s }
            }
            if !mapNote.isEmpty { TourEditor.log(mapNote, folder: folder) }
            var p = project
            if adding {
                let saved = Tour.load(folder) ?? tour
                let stitched = saved.stops.filter { $0.stitched }.count
                let missing = saved.stops.count - stitched
                p.summary = missing == 0 ? "Tour · \(stitched) stops" : "Tour · \(stitched) stops (\(missing) not stitched)"
            } else {
                p.summary = outcome.failed == 0 ? "Tour · \(outcome.stitched) stops"
                                                : "Tour · \(outcome.stitched) stops (\(outcome.failed) not stitched)"
            }
            store.save(p)
            onSaved(p)
            dismiss()
        }
    }

    /// The walked paths of this session were recorded in its coordinates at the time; move each with its two stops
    /// (ends exactly onto the corrected stops, the middle by a blend of the two corrections), then turn them into
    /// tour coordinates. Legs from earlier sessions are left as they are.
    private func correctLegs(raw: [Int: SIMD3<Float>], corrected: [Int: SIMD3<Float>], alignment: TourGraph.Alignment) {
        guard var legs = tour.legs, !rawLegs.isEmpty else { return }
        var placed: [Int: SIMD3<Float>] = [:]
        for stop in tour.stops { placed[stop.id] = stop.point }
        for leg in rawLegs where legs.indices.contains(leg.index) {
            let startShift = correction(of: leg.from, raw: raw, corrected: corrected)
            let endShift = correction(of: leg.to, raw: raw, corrected: corrected)
            let moved = TourGraph.shift(leg.points, startShift: startShift, endShift: endShift)
            let points = tourPoints(moved, with: alignment, from: placed[leg.from], to: placed[leg.to])
            legs[leg.index].points = Tour.arrays(points)
        }
        tour.legs = legs
    }

    /// How far ARKit moved a stop of this session (or the "I'm here" spot), in session coordinates; zero for others.
    private func correction(of id: Int, raw: [Int: SIMD3<Float>], corrected: [Int: SIMD3<Float>]) -> SIMD3<Float> {
        guard let a = raw[id], let b = corrected[id] else { return SIMD3<Float>(0, 0, 0) }
        return b - a
    }

    private func askCancel() {
        let empty: Bool = adding ? newCount == 0 : tour.stops.isEmpty
        if empty { cancel() } else { confirmCancel = true }
    }

    private func cancel() {
        findToken = nil
        model.stop()
        if adding {
            // Put the tour back as it was and remove the new stops' folders.
            original?.save(folder)
            for id in rawPositions.keys { try? FileManager.default.removeItem(at: stopFolder(id)) }
            dismiss()
            return
        }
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
    /// Plan B5: "Add stops" is open, starting from this stop (id).
    @State private var addFrom: AddRequest? = nil
    /// Plan G1: the "Make video" sheet.
    @State private var showVideo = false

    private struct AddRequest: Identifiable {
        var id = UUID()
        var stopID: Int?
    }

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
            .confirmationDialog(stopActions.map { String(localized: "Stop \($0 + 1)") } ?? String(localized: "Stop"),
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
            .confirmationDialog(deleteStop.map { String(localized: "Delete stop \($0 + 1)?") } ?? String(localized: "Delete stop?"),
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
            .fullScreenCover(item: $addFrom) { request in
                TourCaptureView(project: current, extending: TourCaptureView.Extend(stopID: request.stopID)) { _ in
                    let folder = store.folder(for: project)
                    let tour = Tour.load(folder)
                    nav.open(folder, at: tour?.stops.firstIndex { $0.id == request.stopID })
                }
                .environmentObject(store)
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
                        Button { requestAdd() } label: { Label("Add stops", systemImage: "plus.circle") }
                        Button { showExport = true } label: { Label("Share as web page", systemImage: "globe") }
                        Button { showVideo = true } label: { Label("Make video", systemImage: "film") }
                    }
                    ProjectInfoMenuItem { showInfo = true }
                } label: { Image(systemName: "ellipsis.circle") }
                .disabled(building)
            }
        }
        .sheet(isPresented: $showInfo) { ProjectInfoSheet(projectID: project.id).environmentObject(store) }
        .sheet(isPresented: $showVideo) { TourVideoSheet(project: current, folder: store.folder(for: project)) }
        // Opened once: coming back from a retake must not jump to the first stop.
        .task { if nav.openFolder == nil { nav.open(store.folder(for: project)) } }
        .onChange(of: useMotion) { _, on in nav.scene.setMotion(on) }
        .onDisappear { nav.scene.stop() }
        .sheet(isPresented: $showReport) {
            NavigationStack {
                ScrollView {
                    Text((try? String(contentsOf: store.url("processing.txt", in: project), encoding: .utf8)) ?? String(localized: "No details yet."))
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

    private func requestAdd() {
        let id: Int? = nav.tour.stops.indices.contains(nav.current) ? nav.tour.stops[nav.current].id : nil
        addFrom = AddRequest(stopID: id)
    }

    private func requestRetake(_ index: Int) {
        guard nav.tour.stops.indices.contains(index) else { return }
        retake = RetakeRequest(id: nav.tour.stops[index].id, number: index + 1)
    }

    private func requestDelete(_ index: Int) {
        guard nav.tour.stops.indices.contains(index) else { return }
        guard nav.tour.stops.count > 1 else {
            note = String(localized: "This is the tour's only stop. To remove it, delete the whole tour from the home screen.")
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
            note = String(localized: "Couldn't delete the stop: \(error.localizedDescription)")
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
        step = String(localized: "Stitching")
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
