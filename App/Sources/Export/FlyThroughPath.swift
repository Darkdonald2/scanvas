import Foundation
import simd

// Plan G1, fly-through video: the pure maths (Foundation + simd only), checked by Tests/FlyThrough/main.swift:
//   swiftc -O App/Sources/Panorama/TourGraph.swift App/Sources/Export/FlyThroughPath.swift Tests/FlyThrough/main.swift \
//     -o fly-test && ./fly-test
//
// - `FlyView` / `FlyViewFile`: the views the user sets in the 3D viewer ("Add view"), kept in `views.json` in the
//   project folder. Optional file; unreadable entries are skipped rather than failing the whole list.
// - `FlyPath`: a smooth camera path through those views. Positions follow a Catmull-Rom spline (Hermite form, with
//   each knot's tangent scaled by the chord of the segment, so uneven spacing does not overshoot and a repeated
//   position gives a still camera). Speed along the path comes from a monotone cubic of distance against time that
//   is flat at both ends (ease in and out) and shares its slope at every view, so the speed has no jumps where two
//   segments meet. Orientations use squad (spherical cubic) on quaternions whose signs are lined up first, so every
//   turn goes the short way round.
// - `TourPanPlan`: for a tour video, which way the camera looks at each stop: from the direction of arrival, turning
//   the shorter way toward the next stop, then a cross-fade. Headings follow TourGraph's convention: heading =
//   atan2(x, -z) of a horizontal direction in tour coordinates (0 is -z, growing toward +x), and a stop's panorama is
//   drawn with the sphere turned by its `rotation` (SceneKit eulerAngles.y), so what lay at session heading h appears
//   at tour heading h - rotation (`TourGraph.tourHeading`).

/// A camera pose in the model's stored coordinates (the scene root's, see `SceneViewer.Coordinator.modelPoint`).
/// `fov` is SceneKit's vertical field of view in degrees.
struct CameraPose: Equatable {
    var position: SIMD3<Float>
    var orientation: simd_quatf
    var fov: Float
}

// MARK: - views.json

/// One saved view. Arrays rather than simd types so the JSON stays plain: position x, y, z (metres) and orientation
/// as a quaternion x, y, z, w.
struct FlyView: Codable, Identifiable, Equatable {
    var id = UUID()
    var position: [Float]
    var orientation: [Float]
    var fov: Float?
    var added: Date?

    init(pose: CameraPose, added: Date = Date()) {
        position = [pose.position.x, pose.position.y, pose.position.z]
        let v: SIMD4<Float> = pose.orientation.vector
        orientation = [v.x, v.y, v.z, v.w]
        fov = pose.fov
        self.added = added
    }

    /// Nil when the stored numbers can't make a pose (wrong count, not finite, zero quaternion).
    var pose: CameraPose? {
        guard position.count == 3, orientation.count == 4 else { return nil }
        for x in position + orientation where !x.isFinite { return nil }
        let p = SIMD3<Float>(position[0], position[1], position[2])
        let v = SIMD4<Float>(orientation[0], orientation[1], orientation[2], orientation[3])
        let length = simd_length(v)
        guard length > 1e-6 else { return nil }
        let q = simd_quatf(vector: v / length)
        var f: Float = fov ?? FlyPath.defaultFOV
        if !f.isFinite { f = FlyPath.defaultFOV }
        f = max(20, min(110, f))
        return CameraPose(position: p, orientation: q, fov: f)
    }
}

enum FlyViewFile {
    static let name = "views.json"

    private struct Container: Codable {
        var version: Int? = 1
        var views: [Lenient]
    }

    /// Decodes one entry, or nothing (so one bad entry does not lose the others).
    private struct Lenient: Codable {
        var view: FlyView?
        init(_ view: FlyView) { self.view = view }
        init(from decoder: Decoder) throws {
            view = try? FlyView(from: decoder)
        }
        func encode(to encoder: Encoder) throws {
            try view?.encode(to: encoder)
        }
    }

    /// The saved views in order; empty when the file is missing or unreadable. Entries without a usable pose are
    /// dropped. A bare JSON array of views is accepted too.
    static func load(_ url: URL) -> [FlyView] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return decode(data)
    }

    static func decode(_ data: Data) -> [FlyView] {
        let decoder = JSONDecoder()
        var entries: [Lenient] = []
        if let c = try? decoder.decode(Container.self, from: data) {
            entries = c.views
        } else if let list = try? decoder.decode([Lenient].self, from: data) {
            entries = list
        }
        return entries.compactMap { $0.view }.filter { $0.pose != nil }
    }

    static func encode(_ views: [FlyView]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Container(views: views.map { Lenient($0) }))
    }

    static func save(_ views: [FlyView], to url: URL) throws {
        try encode(views).write(to: url, options: .atomic)
    }
}

// MARK: - The path through the views

struct FlyPath {
    static let defaultFOV: Float = 60
    /// Arc-length samples per segment, for moving at a set speed along each curved segment.
    static let samplesPerSegment = 64

    /// The views (quaternion signs lined up so each is on the same side as the one before).
    private(set) var keys: [CameraPose]
    /// When the path is at each view (seconds from the start); `times[0]` is 0 and the last is `duration`.
    private(set) var times: [Double]
    var duration: Double { times[times.count - 1] }

    /// Distance along the path at each view (metres).
    private var arcAtKey: [Double] = []
    /// Slope of distance against time at each view (metres a second): the speed there.
    private var speedAtKey: [Double] = []
    /// Per segment: tangent directions at its two ends, and its arc-length table (distance from the segment's start
    /// at u = k / samplesPerSegment).
    private var tangents: [SIMD3<Float>] = []
    private var tables: [[Double]] = []
    /// Squad's inner control quaternions, one per view.
    private var inner: [simd_quatf] = []

    /// A path through `poses` taking about `secondsPerSegment` per segment on average. Segments that move or turn
    /// more get more time (each between about half and twice the average). Nil with fewer than two poses or a
    /// duration that is not positive.
    init?(_ poses: [CameraPose], secondsPerSegment: Double) {
        guard poses.count >= 2, secondsPerSegment > 0, secondsPerSegment.isFinite else { return nil }
        var aligned: [CameraPose] = []
        for (k, pose) in poses.enumerated() {
            var p = pose
            p.orientation = simd_normalize(p.orientation)
            if k > 0, simd_dot(aligned[k - 1].orientation.vector, p.orientation.vector) < 0 {
                p.orientation = simd_quatf(vector: -p.orientation.vector)
            }
            aligned.append(p)
        }
        keys = aligned
        times = FlyPath.segmentTimes(aligned, secondsPerSegment: secondsPerSegment)
        buildTangents()
        buildTables()
        buildSpeeds()
        buildInner()
    }

    /// Start times of the views. Each segment's weight is 0.5 + 0.5 * (its cost / the mean cost), where the cost is
    /// metres / 0.8 plus radians turned / 0.7; the weights share out secondsPerSegment * segments.
    static func segmentTimes(_ keys: [CameraPose], secondsPerSegment: Double) -> [Double] {
        let n = keys.count - 1
        var costs: [Double] = []
        for i in 0..<n {
            let d = Double(simd_distance(keys[i].position, keys[i + 1].position))
            let a = Double(angleBetween(keys[i].orientation, keys[i + 1].orientation))
            costs.append(d / 0.8 + a / 0.7)
        }
        let mean = costs.reduce(0, +) / Double(n)
        var weights: [Double] = []
        for c in costs {
            let w: Double = mean > 1e-9 ? 0.5 + 0.5 * c / mean : 1
            weights.append(w)
        }
        let sum = weights.reduce(0, +)
        let total = secondsPerSegment * Double(n)
        var out: [Double] = [0]
        for w in weights {
            let step = total * w / sum
            out.append(out[out.count - 1] + step)
        }
        out[out.count - 1] = total
        return out
    }

    /// The angle (radians, 0...pi) between two orientations, the short way.
    static func angleBetween(_ a: simd_quatf, _ b: simd_quatf) -> Float {
        let d = abs(simd_dot(simd_normalize(a).vector, simd_normalize(b).vector))
        return 2 * acos(min(1, d))
    }

    // MARK: Positions (Catmull-Rom in Hermite form)

    /// Unit-ish direction at each view: (next - previous) / (the two chords), or the single chord at the ends.
    private mutating func buildTangents() {
        let n = keys.count
        var out: [SIMD3<Float>] = []
        for j in 0..<n {
            let prev = keys[max(0, j - 1)].position
            let next = keys[min(n - 1, j + 1)].position
            let here = keys[j].position
            let before = simd_distance(here, prev)
            let after = simd_distance(next, here)
            let span: Float = before + after
            if span < 1e-6 {
                out.append(SIMD3<Float>(0, 0, 0))
            } else {
                let d: SIMD3<Float> = next - prev
                out.append(d / span)
            }
        }
        tangents = out
    }

    /// Position on segment i at u (0...1).
    private func point(_ i: Int, _ u: Float) -> SIMD3<Float> {
        let a = keys[i].position
        let b = keys[i + 1].position
        let chord = simd_distance(a, b)
        if chord < 1e-5 { return a }
        let ta: SIMD3<Float> = tangents[i] * chord
        let tb: SIMD3<Float> = tangents[i + 1] * chord
        let u2 = u * u
        let u3 = u2 * u
        let h00: Float = 2 * u3 - 3 * u2 + 1
        let h10: Float = u3 - 2 * u2 + u
        let h01: Float = -2 * u3 + 3 * u2
        let h11: Float = u3 - u2
        let p: SIMD3<Float> = a * h00 + ta * h10
        let q: SIMD3<Float> = b * h01 + tb * h11
        return p + q
    }

    private mutating func buildTables() {
        let m = FlyPath.samplesPerSegment
        var all: [[Double]] = []
        var arc: [Double] = [0]
        for i in 0..<(keys.count - 1) {
            var table: [Double] = [0]
            var last = point(i, 0)
            for k in 1...m {
                let p = point(i, Float(k) / Float(m))
                table.append(table[k - 1] + Double(simd_distance(p, last)))
                last = p
            }
            all.append(table)
            arc.append(arc[i] + table[m])
        }
        tables = all
        arcAtKey = arc
    }

    /// Speeds at the views: 0 at both ends (ease in and out); inside, the harmonic mean of the two segments' average
    /// speeds (0 when either is still), which keeps distance rising steadily (no backing up) and is shared by both
    /// segments, so the speed is continuous there.
    private mutating func buildSpeeds() {
        let n = keys.count
        var secant: [Double] = []
        for i in 0..<(n - 1) {
            let dt = times[i + 1] - times[i]
            let ds = arcAtKey[i + 1] - arcAtKey[i]
            secant.append(dt > 1e-9 ? ds / dt : 0)
        }
        var out = [Double](repeating: 0, count: n)
        if n > 2 {
            for j in 1..<(n - 1) {
                let a = secant[j - 1]
                let b = secant[j]
                if a > 1e-9 && b > 1e-9 { out[j] = 2 * a * b / (a + b) }
            }
        }
        speedAtKey = out
    }

    /// Distance along segment i (from its start) at time fraction tau, by cubic Hermite of distance against time.
    private func arc(_ i: Int, _ tau: Double) -> Double {
        let dt = times[i + 1] - times[i]
        let s0 = 0.0
        let s1 = arcAtKey[i + 1] - arcAtKey[i]
        let m0 = speedAtKey[i] * dt
        let m1 = speedAtKey[i + 1] * dt
        let t2 = tau * tau
        let t3 = t2 * tau
        let h00 = 2 * t3 - 3 * t2 + 1
        let h10 = t3 - 2 * t2 + tau
        let h01 = -2 * t3 + 3 * t2
        let h11 = t3 - t2
        let s = h00 * s0 + h10 * m0 + h01 * s1 + h11 * m1
        return max(0, min(s1, s))
    }

    /// The u on segment i where the distance from its start is s (linear between the table's samples).
    private func parameter(_ i: Int, distance s: Double) -> Float {
        let table = tables[i]
        let m = FlyPath.samplesPerSegment
        let total = table[m]
        if total < 1e-9 { return 0 }
        if s <= 0 { return 0 }
        if s >= total { return 1 }
        var lo = 0
        var hi = m
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if table[mid] < s { lo = mid } else { hi = mid }
        }
        let span = table[hi] - table[lo]
        let f: Double = span > 1e-12 ? (s - table[lo]) / span : 0
        return Float((Double(lo) + f) / Double(m))
    }

    // MARK: Orientations (squad)

    private static func log(_ q: simd_quatf) -> SIMD3<Float> {
        let v: SIMD3<Float> = q.imag
        let s = simd_length(v)
        if s < 1e-7 { return SIMD3<Float>(0, 0, 0) }
        let angle = atan2(s, q.real)
        return v * (angle / s)
    }

    private static func exp(_ v: SIMD3<Float>) -> simd_quatf {
        let angle = simd_length(v)
        if angle < 1e-7 { return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1) }
        let axis: SIMD3<Float> = v * (sin(angle) / angle)
        return simd_quatf(ix: axis.x, iy: axis.y, iz: axis.z, r: cos(angle))
    }

    private mutating func buildInner() {
        let n = keys.count
        var out: [simd_quatf] = []
        for j in 0..<n {
            let q = keys[j].orientation
            let prev = keys[max(0, j - 1)].orientation
            let next = keys[min(n - 1, j + 1)].orientation
            let inv = q.inverse
            let a: SIMD3<Float> = FlyPath.log(inv * next)
            let b: SIMD3<Float> = FlyPath.log(inv * prev)
            let sum: SIMD3<Float> = a + b
            let c = FlyPath.exp(sum * -0.25)
            out.append(simd_normalize(q * c))
        }
        inner = out
    }

    private func orientation(_ i: Int, _ u: Float) -> simd_quatf {
        let a = keys[i].orientation
        let b = keys[i + 1].orientation
        let outer = simd_slerp(a, b, u)
        let middle = simd_slerp(inner[i], inner[i + 1], u)
        let w: Float = 2 * u * (1 - u)
        return simd_normalize(simd_slerp(outer, middle, w))
    }

    /// Time fraction for turning and zoom: eased at the first and last views, linear in between.
    private func turnFraction(_ i: Int, _ tau: Float) -> Float {
        let last = keys.count - 2
        if i == 0 && i == last { return tau * tau * (3 - 2 * tau) }
        if i == 0 { return tau * tau * (2 - tau) }
        if i == last {
            let r = 1 - tau
            return 1 - r * r * (2 - r)
        }
        return tau
    }

    // MARK: Sampling

    /// The segment and time fraction at time t (clamped to the path).
    func locate(_ t: Double) -> (segment: Int, tau: Double) {
        let n = keys.count - 1
        let clamped = max(0, min(duration, t))
        var i = 0
        while i < n - 1 && clamped >= times[i + 1] { i += 1 }
        let dt = times[i + 1] - times[i]
        let tau: Double = dt > 1e-9 ? (clamped - times[i]) / dt : 1
        return (i, max(0, min(1, tau)))
    }

    /// The camera at time t seconds (clamped to 0...duration).
    func sample(at t: Double) -> CameraPose {
        let where_ = locate(t)
        let i = where_.segment
        let tau = where_.tau
        let s = arc(i, tau)
        let u = parameter(i, distance: s)
        let p = point(i, u)
        let turn = turnFraction(i, Float(tau))
        let q = orientation(i, turn)
        let fa = keys[i].fov
        let fb = keys[i + 1].fov
        let f: Float = fa + (fb - fa) * turn
        return CameraPose(position: p, orientation: q, fov: f)
    }

    /// Distance along the whole path at time t (for tests and progress).
    func distance(at t: Double) -> Double {
        let where_ = locate(t)
        return arcAtKey[where_.segment] + arc(where_.segment, where_.tau)
    }

    var length: Double { arcAtKey[arcAtKey.count - 1] }
}

// MARK: - Tour pan plan

/// What the camera does at one stop of a tour video.
struct TourPan: Equatable {
    /// Tour heading the camera faces when the stop appears (radians, TourGraph convention).
    var start: Float
    /// Signed turn over the pan (radians): positive turns toward +heading (clockwise seen from above).
    var turn: Float
    /// Seconds of panning at this stop (the cross-fade to the next stop follows).
    var seconds: Double

    var end: Float { TourGraph.wrap(start + turn) }
}

enum TourPanPlan {
    static let panSeconds: Double = 3
    static let fadeSeconds: Double = 1
    /// A tour with one stop turns all the way round, slowly.
    static let singleStopSeconds: Double = 8
    /// The last stop has no next stop to turn to: it turns this far to the right.
    static let lastStopTurn: Float = Float.pi / 2
    /// Closer than this across, two stops give no usable direction.
    static let minimumStep: Float = 0.1

    /// Tour heading of a horizontal direction: atan2(x, -z) (TourGraph's convention).
    static func heading(of d: SIMD3<Float>) -> Float {
        atan2(d.x, -d.z)
    }

    /// The SceneKit yaw (eulerAngles.y of the camera node) that looks along tour heading h. A node turned by yaw
    /// about y looks along (-sin yaw, 0, -cos yaw), whose heading is -yaw (see PanoSceneController.currentHeading).
    static func cameraYaw(forHeading h: Float) -> Float {
        -h
    }

    /// The pan at every stop, in the order given (positions in tour coordinates, `rotation` as stored per stop).
    /// - start: the direction of arrival (from the previous stop to this one). The first stop starts facing the
    ///   middle of its panorama, which the viewer draws at tour heading -rotation (`TourGraph.tourHeading`).
    /// - turn: toward the next stop, the shorter way round. The last stop turns `lastStopTurn`; a single stop turns
    ///   a full circle.
    /// Stops too close to tell a direction keep the heading they arrived with.
    static func plan(positions: [SIMD3<Float>], rotations: [Float]) -> [TourPan] {
        let n = positions.count
        guard n > 0 else { return [] }
        if n == 1 {
            let r: Float = rotations.first ?? 0
            let start = TourGraph.tourHeading(panoramaHeading: 0, rotation: r)
            return [TourPan(start: start, turn: 2 * Float.pi, seconds: singleStopSeconds)]
        }
        var out: [TourPan] = []
        var facing: Float = TourGraph.tourHeading(panoramaHeading: 0, rotation: rotations.first ?? 0)
        for k in 0..<n {
            var start = facing
            if k > 0, let h = direction(from: positions[k - 1], to: positions[k]) { start = h }
            var turn: Float = 0
            if k == n - 1 {
                turn = lastStopTurn
            } else if let toward = direction(from: positions[k], to: positions[k + 1]) {
                turn = TourGraph.wrap(toward - start)
            }
            let pan = TourPan(start: start, turn: turn, seconds: panSeconds)
            out.append(pan)
            facing = pan.end
        }
        return out
    }

    /// Heading from a to b, or nil when they are closer than `minimumStep` across.
    static func direction(from a: SIMD3<Float>, to b: SIMD3<Float>) -> Float? {
        let d: SIMD3<Float> = b - a
        let across = simd_length(SIMD2<Float>(d.x, d.z))
        guard across >= minimumStep else { return nil }
        return heading(of: d)
    }

    /// Total length of the video for these pans.
    static func duration(_ pans: [TourPan]) -> Double {
        var total = 0.0
        for p in pans { total += p.seconds }
        if pans.count > 1 { total += fadeSeconds * Double(pans.count - 1) }
        return total
    }

    /// One moment of the tour video.
    struct Frame: Equatable {
        /// The stop shown (index into the pans).
        var stop: Int
        /// Fading toward stop + 1: 0 shows only `stop`, 1 only the next one.
        var mix: Float
        /// The tour heading the camera faces.
        var heading: Float
        /// Field of view relative to the normal one (a small push forward while fading, as the viewer does).
        var zoom: Float
    }

    static let fadeZoom: Float = 0.85
    /// The first part of a pan in which the zoom returns to normal after a fade.
    static let zoomBackSeconds: Double = 0.6

    static func smooth(_ x: Float) -> Float {
        let c = max(0, min(1, x))
        return c * c * (3 - 2 * c)
    }

    /// The frame at time t: pans and fades one after another (pan 0, fade 0→1, pan 1, ...).
    static func frame(at t: Double, pans: [TourPan]) -> Frame {
        guard !pans.isEmpty else { return Frame(stop: 0, mix: 0, heading: 0, zoom: 1) }
        var clock = max(0, t)
        for k in pans.indices {
            let pan = pans[k]
            let isLast = k == pans.count - 1
            if clock < pan.seconds || isLast {
                let tau = Float(pan.seconds > 0 ? min(1, clock / pan.seconds) : 1)
                let heading = TourGraph.wrap(pan.start + pan.turn * smooth(tau))
                var zoom: Float = 1
                if k > 0 && clock < zoomBackSeconds {
                    let back = smooth(Float(clock / zoomBackSeconds))
                    zoom = fadeZoom + (1 - fadeZoom) * back
                }
                return Frame(stop: k, mix: 0, heading: heading, zoom: zoom)
            }
            clock -= pan.seconds
            if clock < fadeSeconds {
                let v = smooth(Float(clock / fadeSeconds))
                let zoom: Float = 1 - (1 - fadeZoom) * v
                return Frame(stop: k, mix: v, heading: pan.end, zoom: zoom)
            }
            clock -= fadeSeconds
        }
        let last = pans[pans.count - 1]
        return Frame(stop: pans.count - 1, mix: 0, heading: last.end, zoom: 1)
    }
}

// MARK: - Video size and frame count

enum FlyVideoShape: String, CaseIterable, Identifiable {
    case landscape = "Landscape 16:9"
    case portrait = "Portrait 9:16"

    var id: String { rawValue }

    /// Pixels: 1920 × 1080 or 1080 × 1920.
    var width: Int { self == .landscape ? 1920 : 1080 }
    var height: Int { self == .landscape ? 1080 : 1920 }
}

enum FlyVideoTiming {
    static let framesPerSecond = 30

    /// Frames for a video of `seconds` (at least one).
    static func frameCount(seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 1 }
        return max(1, Int((seconds * Double(framesPerSecond)).rounded(.up)))
    }

    /// Time of frame k (seconds).
    static func time(ofFrame k: Int) -> Double {
        Double(k) / Double(framesPerSecond)
    }
}
