import Foundation
import simd

/// Limits for the coverage model (plan A3). All in metres and degrees.
enum CoverageLimits {
    /// Side of one coverage cell.
    static let cellSize: Float = 0.10
    /// Up to this distance from the camera a photo sees the surface at full detail (distance term 1).
    static let bestDistance: Float = 1.5
    /// From `bestDistance` the distance term falls linearly to `farTerm` at this distance.
    static let lowDistance: Float = 4.0
    /// Distance term from `lowDistance` out to `maxDistance` (low: a far photo is better than none, but only "weak").
    static let farTerm: Float = 0.3
    /// Samples further than this are ignored (LiDAR depth is unreliable out there).
    static let maxDistance: Float = 6.0
    /// Samples nearer than this are ignored (LiDAR gives no depth that close).
    static let minDistance: Float = 0.2
    /// Up to this angle between the surface normal and the direction to the camera, the angle term is 1.
    static let headOnAngle: Float = 30
    /// From `headOnAngle` the angle term falls linearly to `obliqueTerm` at this angle.
    static let obliqueAngle: Float = 70
    /// Angle term between `obliqueAngle` and `grazingAngle` (low: the surface is seen, but squashed).
    static let obliqueTerm: Float = 0.3
    /// Beyond this angle (or from behind) the photo does not count at all.
    static let grazingAngle: Float = 85
    /// A photo that is not sharp counts this much of its score.
    static let unsharpFactor: Float = 0.5
    /// Score at or above which a cell is well covered.
    static let goodScore: Float = 0.6
    /// Score at or above which a cell is weakly covered (below: not photographed).
    static let weakScore: Float = 0.25
    /// A keyframe counts as sharp when its sharpness is at least this share of the scan's running mean.
    static let sharpFraction: Float = 0.8
    /// Depth samples: every this many pixels of the 256×192 keyframe depth (about 3 000 points a photo).
    static let sampleStep = 4
    /// Neighbouring depth samples further apart than this (plus `edgeJumpPerMetre` × depth) mark a depth edge;
    /// those samples are skipped (same rule as the camera refiner).
    static let edgeJump: Float = 0.02
    static let edgeJumpPerMetre: Float = 0.04
}

/// How well the photos taken so far cover the surface, in 10 cm cells (plan A3).
///
/// For each saved photo keyframe the caller adds world-space depth samples, their surface normals and the camera
/// position. Each cell keeps the best score any photo has given it; the score combines distance (best within
/// 1.5 m, low by 4 m), the angle between the surface normal and the direction to the camera (best head-on, low
/// beyond 70°) and whether the photo was sharp (halved if not). See `CoverageLimits`.
///
/// Thread safety: a final class with an internal lock. The scanner adds samples on the ARSession delegate queue
/// (the main queue in `MeshScanner`), while the coverage view (A4) and the finish check (A5) may read it from the
/// main queue or from the processing queue after the scan stops. A lock taken once per call is cheap and keeps
/// that safe whichever queue the readers end up on; confining it to one queue would have to be re-checked by
/// every future caller.
final class Coverage {
    enum Level: Int, Comparable {
        case none = 0, weak = 1, good = 2
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    private var cells: [Int64: Float] = [:]
    private var changes = 0
    private let lock = NSLock()

    init() {}

    /// Increases whenever any cell's level changes (also on `reset()` of a non-empty model), so a view can
    /// redraw only when something changed. Unchanged levels leave it alone.
    var version: Int {
        lock.lock(); defer { lock.unlock() }
        return changes
    }

    /// Number of cells with a score above zero.
    var cellCount: Int {
        lock.lock(); defer { lock.unlock() }
        return cells.count
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        if !cells.isEmpty { changes += 1 }
        cells.removeAll(keepingCapacity: true)
    }

    /// Adds one photo's depth samples (world space). `normals` must match `points` one to one, or be nil: then
    /// there is no surface direction, and the angle term uses the angle between the view ray and the camera's
    /// `forward` direction instead (points near the edge of the photo count as more oblique), or 1 when `forward`
    /// is nil too. That is a stand-in only; real normals are much better.
    func add(points: [SIMD3<Float>], normals: [SIMD3<Float>]?, camera: SIMD3<Float>,
             sharp: Bool, forward: SIMD3<Float>? = nil) {
        let useNormals: [SIMD3<Float>]? = (normals?.count == points.count) ? normals : nil
        let sharpness: Float = sharp ? 1 : CoverageLimits.unsharpFactor
        lock.lock(); defer { lock.unlock() }
        var changed = false
        for i in 0..<points.count {
            let p = points[i]
            let ray: SIMD3<Float> = p - camera
            let distance = simd_length(ray)
            guard distance >= CoverageLimits.minDistance, distance <= CoverageLimits.maxDistance else { continue }
            let toCamera: SIMD3<Float> = -ray / distance
            var cosine: Float = 1
            if let n = useNormals?[i] {
                cosine = simd_dot(n, toCamera)
            } else if let f = forward {
                cosine = simd_dot(f, -toCamera)
            }
            let angle = Self.angleTerm(cosine)
            guard angle > 0 else { continue }
            let score: Float = Self.distanceTerm(distance) * angle * sharpness
            let key = Self.key(p)
            let old = cells[key] ?? 0
            guard score > old else { continue }
            cells[key] = score
            if Self.level(old) != Self.level(score) { changed = true }
        }
        if changed { changes += 1 }
    }

    /// The level of the cell holding `point`. If that cell was never seen, the best of its six face neighbours
    /// is used, because depth samples and mesh vertices on a surface lying along a cell boundary can fall on
    /// either side of it.
    func level(at point: SIMD3<Float>) -> Level {
        lock.lock(); defer { lock.unlock() }
        return Self.level(scoreLocked(point))
    }

    /// `level(at:)` for many points (the coverage view classifies thousands of faces at once). The lock is taken
    /// per chunk of points rather than once for all, so a long call never holds up the scanner's `add` for long.
    func levels(at points: [SIMD3<Float>]) -> [Level] {
        var out: [Level] = []
        out.reserveCapacity(points.count)
        let chunk = 2048
        var start = 0
        while start < points.count {
            let end = min(points.count, start + chunk)
            lock.lock()
            for i in start..<end { out.append(Self.level(scoreLocked(points[i]))) }
            lock.unlock()
            start = end
        }
        return out
    }

    /// Same as `level(at:)` (the name used in PLAN.md).
    func state(at point: SIMD3<Float>) -> Level { level(at: point) }

    /// The best score seen for the cell holding `point` (with the same neighbour fallback as `level(at:)`).
    func score(at point: SIMD3<Float>) -> Float {
        lock.lock(); defer { lock.unlock() }
        return scoreLocked(point)
    }

    /// How many of `vertices` are in good, weak and unphotographed cells. The three add up to `vertices.count`.
    func summary(over vertices: [SIMD3<Float>]) -> (good: Int, weak: Int, none: Int) {
        lock.lock(); defer { lock.unlock() }
        var good = 0, weak = 0, none = 0
        for v in vertices {
            switch Self.level(scoreLocked(v)) {
            case .good: good += 1
            case .weak: weak += 1
            case .none: none += 1
            }
        }
        return (good, weak, none)
    }

    // MARK: Scoring

    static func level(_ score: Float) -> Level {
        if score >= CoverageLimits.goodScore { return .good }
        if score >= CoverageLimits.weakScore { return .weak }
        return .none
    }

    /// 1 up to `bestDistance`, falling linearly to `farTerm` at `lowDistance`, `farTerm` beyond, 0 past `maxDistance`.
    static func distanceTerm(_ d: Float) -> Float {
        if d > CoverageLimits.maxDistance { return 0 }
        if d <= CoverageLimits.bestDistance { return 1 }
        if d >= CoverageLimits.lowDistance { return CoverageLimits.farTerm }
        let span: Float = CoverageLimits.lowDistance - CoverageLimits.bestDistance
        let t: Float = (d - CoverageLimits.bestDistance) / span
        return 1 - t * (1 - CoverageLimits.farTerm)
    }

    /// From the cosine between the surface normal and the direction to the camera: 1 up to `headOnAngle`,
    /// falling linearly to `obliqueTerm` at `obliqueAngle`, `obliqueTerm` up to `grazingAngle`, then 0.
    static func angleTerm(_ cosine: Float) -> Float {
        let c = min(1, max(-1, cosine))
        let degrees: Float = acos(c) * 180 / Float.pi
        if degrees > CoverageLimits.grazingAngle { return 0 }
        if degrees >= CoverageLimits.obliqueAngle { return CoverageLimits.obliqueTerm }
        if degrees <= CoverageLimits.headOnAngle { return 1 }
        let span: Float = CoverageLimits.obliqueAngle - CoverageLimits.headOnAngle
        let t: Float = (degrees - CoverageLimits.headOnAngle) / span
        return 1 - t * (1 - CoverageLimits.obliqueTerm)
    }

    // MARK: Cells

    /// Integer cell coordinates packed 21 bits each into one Int64 (±104 km at 10 cm, far more than a scan).
    static func key(_ p: SIMD3<Float>) -> Int64 {
        let s = CoverageLimits.cellSize
        let x = Int64(floor(p.x / s)), y = Int64(floor(p.y / s)), z = Int64(floor(p.z / s))
        return key(x, y, z)
    }

    static func key(_ x: Int64, _ y: Int64, _ z: Int64) -> Int64 {
        let mask: Int64 = (1 << 21) - 1
        let a: Int64 = (x & mask) << 42
        let b: Int64 = (y & mask) << 21
        return a | b | (z & mask)
    }

    /// Caller holds the lock.
    private func scoreLocked(_ p: SIMD3<Float>) -> Float {
        let s = CoverageLimits.cellSize
        let x = Int64(floor(p.x / s)), y = Int64(floor(p.y / s)), z = Int64(floor(p.z / s))
        if let own = cells[Self.key(x, y, z)] { return own }
        var best: Float = 0
        let steps: [(Int64, Int64, Int64)] = [(1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1)]
        for d in steps {
            let v = cells[Self.key(x + d.0, y + d.1, z + d.2)] ?? 0
            best = max(best, v)
        }
        return best
    }

    // MARK: Depth samples

    /// World-space points and normals from a keyframe's down-sampled depth map, on a grid every `step` pixels.
    /// Same conventions as `CameraRefiner.depthSamples` and `MeshScanner.colourize`: pixel (u, v) at depth z is the
    /// camera-space point ((u − cx) / fx · z, −(v − cy) / fy · z, −z), in the camera image's own (sensor) orientation,
    /// and `cameraToWorld` is ARKit's camera transform. Normals come from the neighbouring grid samples and are
    /// turned to face the camera. Samples on depth edges, or whose neighbours have no depth, are skipped.
    static func depthSamples<D: BinaryFloatingPoint>(depth: [D], width w: Int, height h: Int,
                                                    fx: Float, fy: Float, cx: Float, cy: Float,
                                                    cameraToWorld: simd_float4x4,
                                                    step: Int = CoverageLimits.sampleStep)
        -> (points: [SIMD3<Float>], normals: [SIMD3<Float>]) {
        var points: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        guard depth.count == w * h, step > 0, w > 2 * step, h > 2 * step else { return (points, normals) }
        points.reserveCapacity((w / step) * (h / step))
        normals.reserveCapacity((w / step) * (h / step))
        let t = cameraToWorld
        let rot = simd_float3x3(SIMD3<Float>(t.columns.0.x, t.columns.0.y, t.columns.0.z),
                                SIMD3<Float>(t.columns.1.x, t.columns.1.y, t.columns.1.z),
                                SIMD3<Float>(t.columns.2.x, t.columns.2.y, t.columns.2.z))
        func point(_ u: Int, _ v: Int, _ z: Float) -> SIMD3<Float> {
            let x: Float = (Float(u) - cx) / fx * z
            let y: Float = -(Float(v) - cy) / fy * z
            return SIMD3<Float>(x, y, -z)
        }
        for v in stride(from: step, to: h - step, by: step) {
            for u in stride(from: step, to: w - step, by: step) {
                let z = Float(depth[v * w + u])
                guard z.isFinite, z >= CoverageLimits.minDistance, z <= CoverageLimits.maxDistance else { continue }
                let zr = Float(depth[v * w + u + step])
                let zl = Float(depth[v * w + u - step])
                let zd = Float(depth[(v + step) * w + u])
                let zu = Float(depth[(v - step) * w + u])
                guard zr > 0, zl > 0, zd > 0, zu > 0 else { continue }
                let limit: Float = CoverageLimits.edgeJump + CoverageLimits.edgeJumpPerMetre * z
                let jump = max(abs(zr - z), abs(zl - z), abs(zd - z), abs(zu - z))
                guard jump < limit else { continue }
                let p = point(u, v, z)
                let across: SIMD3<Float> = point(u + step, v, zr) - point(u - step, v, zl)
                let down: SIMD3<Float> = point(u, v + step, zd) - point(u, v - step, zu)
                var n: SIMD3<Float> = simd_cross(across, down)
                let len = simd_length(n)
                guard len > 1e-9 else { continue }
                n /= len
                // The camera is at the origin here: make the normal face it.
                if simd_dot(n, p) > 0 { n = -n }
                let world: SIMD4<Float> = t * SIMD4<Float>(p, 1)
                points.append(SIMD3<Float>(world.x, world.y, world.z))
                normals.append(simd_normalize(rot * n))
            }
        }
        return (points, normals)
    }
}
