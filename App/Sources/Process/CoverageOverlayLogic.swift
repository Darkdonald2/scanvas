import Foundation
import simd

/// Limits for the coverage view drawn over the live mesh while scanning (plan A4). Times in seconds.
enum CoverageOverlayLimits {
    /// At most this many mesh anchors are rebuilt in one pass.
    static let anchorsPerPass = 3
    /// Passes a second when the phone keeps up (the most allowed).
    static let maxPassesPerSecond: Double = 4
    /// The self-throttle never goes below this many passes a second.
    static let minPassesPerSecond: Double = 0.5
    /// If one pass's main-thread part (scheduling plus making the meshes) takes longer than this on average over
    /// `budgetWindow`, the pass rate is halved.
    static let mainThreadBudget: Double = 0.012
    static let budgetWindow: TimeInterval = 2
    /// When the average over a window is below this, the pass rate goes back up by `restoreFactor` (slowly).
    static let restoreBelow: Double = 0.006
    static let restoreFactor: Double = 1.25
    /// An anchor that has waited longer than this for a rebuild gets one slot of the next pass, whatever its
    /// distance, so far anchors are not starved by near ones that keep changing.
    static let starveAfter: TimeInterval = 3
    /// Slots of a pass that may go to starved anchors (the rest go to the nearest).
    static let starvedSlots = 1
    /// Overlay opacity: well photographed (green) and weak (amber). Not photographed gets no overlay.
    static let goodOpacity: Float = 0.25
    static let weakOpacity: Float = 0.35
    /// While the overlay is showing (and has something to show), RealityKit's own wireframe of the mesh is hidden:
    /// its colours would fight with green and amber. It comes back when the overlay is turned off.
    static let hideWireframe = true
    /// The legend shows for this long when recording starts and when the overlay is turned on.
    static let legendSeconds: TimeInterval = 6
}

/// Faces of one level, with only the vertices they use (positions in the mesh anchor's own space).
struct OverlayPart {
    var positions: [SIMD3<Float>] = []
    var indices: [UInt32] = []
    var isEmpty: Bool { indices.isEmpty }
    var triangleCount: Int { indices.count / 3 }
}

/// One mesh anchor's overlay: good faces (green) and weak faces (amber). Faces not photographed are in neither.
struct OverlayParts {
    var good = OverlayPart()
    var weak = OverlayPart()
}

/// What the scheduler knows about one mesh anchor.
struct OverlayCandidate<ID: Hashable> {
    var id: ID
    /// Distance from the camera to the anchor (metres).
    var distance: Float
    /// Increases whenever the anchor's geometry changes.
    var geometryStamp: Int
    /// Geometry stamp and coverage version the overlay was last built from (nil: never built).
    var builtStamp: Int?
    var builtVersion: Int?
    /// When the anchor was first seen and when its overlay was last built.
    var firstSeen: TimeInterval
    var lastBuilt: TimeInterval?
}

/// The coverage view's pure logic (plan A4): which faces get which colour, and which anchors to rebuild next.
/// Foundation + simd only, so it is tested on its own (Tests/CoverageOverlay).
enum CoverageOverlayLogic {

    // MARK: Faces

    /// Splits a mesh anchor's faces by the coverage level at each face's centroid. `vertices` are in the anchor's
    /// space, `faces` holds three indices per triangle, and `transform` takes anchor space to world space (where
    /// the coverage cells are). `levels` returns one level per world-space point. Triangles with an index out of
    /// range are skipped. Each part keeps only the vertices it uses, still in anchor space.
    static func split(vertices: [SIMD3<Float>], faces: [UInt32], transform: simd_float4x4,
                      levels: ([SIMD3<Float>]) -> [Coverage.Level]) -> OverlayParts {
        var parts = OverlayParts()
        let n = vertices.count
        let faceCount = faces.count / 3
        guard n > 0, faceCount > 0 else { return parts }
        var centroids: [SIMD3<Float>] = []
        var kept: [Int] = []
        centroids.reserveCapacity(faceCount)
        kept.reserveCapacity(faceCount)
        for f in 0..<faceCount {
            let a = Int(faces[3 * f])
            let b = Int(faces[3 * f + 1])
            let c = Int(faces[3 * f + 2])
            guard a < n, b < n, c < n else { continue }
            let sum: SIMD3<Float> = vertices[a] + vertices[b] + vertices[c]
            let local: SIMD3<Float> = sum / 3
            let world: SIMD4<Float> = transform * SIMD4<Float>(local, 1)
            centroids.append(SIMD3<Float>(world.x, world.y, world.z))
            kept.append(f)
        }
        let found = levels(centroids)
        guard found.count == centroids.count else { return parts }
        var goodMap = [Int32](repeating: -1, count: n)
        var weakMap = [Int32](repeating: -1, count: n)
        for k in 0..<kept.count {
            let f = kept[k]
            switch found[k] {
            case .good: append(face: f, faces: faces, vertices: vertices, into: &parts.good, map: &goodMap)
            case .weak: append(face: f, faces: faces, vertices: vertices, into: &parts.weak, map: &weakMap)
            case .none: break
            }
        }
        return parts
    }

    /// Same, reading the levels from a coverage model.
    static func split(vertices: [SIMD3<Float>], faces: [UInt32], transform: simd_float4x4,
                      coverage: Coverage) -> OverlayParts {
        split(vertices: vertices, faces: faces, transform: transform) { coverage.levels(at: $0) }
    }

    private static func append(face f: Int, faces: [UInt32], vertices: [SIMD3<Float>],
                               into part: inout OverlayPart, map: inout [Int32]) {
        for corner in 0..<3 {
            let v = Int(faces[3 * f + corner])
            var index = map[v]
            if index < 0 {
                index = Int32(part.positions.count)
                map[v] = index
                part.positions.append(vertices[v])
            }
            part.indices.append(UInt32(index))
        }
    }

    // MARK: Scheduling

    /// True when the anchor's overlay is missing or out of date (its geometry or the coverage changed since).
    static func needsRebuild<ID>(_ c: OverlayCandidate<ID>, version: Int) -> Bool {
        guard let stamp = c.builtStamp, let built = c.builtVersion else { return true }
        return stamp != c.geometryStamp || built != version
    }

    /// Which anchors to rebuild in this pass, at most `budget`. Only anchors that need a rebuild are picked.
    /// Up to `CoverageOverlayLimits.starvedSlots` go to anchors that have waited longer than `starveAfter` (the
    /// longest-waiting first); the rest go to the anchors nearest the camera.
    static func pick<ID>(_ candidates: [OverlayCandidate<ID>], version: Int, now: TimeInterval,
                         budget: Int = CoverageOverlayLimits.anchorsPerPass) -> [ID] {
        guard budget > 0 else { return [] }
        let stale = candidates.filter { needsRebuild($0, version: version) }
        guard !stale.isEmpty else { return [] }
        func waitingSince(_ c: OverlayCandidate<ID>) -> TimeInterval { c.lastBuilt ?? c.firstSeen }
        let limit = CoverageOverlayLimits.starveAfter
        let starved = stale.filter { now - waitingSince($0) > limit }
            .sorted { waitingSince($0) < waitingSince($1) }
        var chosen: [ID] = []
        var taken = Set<ID>()
        let starvedSlots = min(budget, CoverageOverlayLimits.starvedSlots)
        for c in starved.prefix(starvedSlots) {
            chosen.append(c.id)
            taken.insert(c.id)
        }
        let nearest = stale.sorted { $0.distance < $1.distance }
        for c in nearest where chosen.count < budget && !taken.contains(c.id) {
            chosen.append(c.id)
            taken.insert(c.id)
        }
        return chosen
    }
}

/// The coverage view's self-throttle (plan A4). Each pass reports how long its main-thread part took. Every
/// `budgetWindow` seconds the average is checked: above `mainThreadBudget` the pass rate halves (down to
/// `minPassesPerSecond`); below `restoreBelow` it creeps back up by `restoreFactor` (up to `maxPassesPerSecond`).
struct OverlayThrottle {
    enum Change: Equatable {
        case slowed(average: Double, passesPerSecond: Double)
        case restored(average: Double, passesPerSecond: Double)
    }

    private(set) var passesPerSecond = CoverageOverlayLimits.maxPassesPerSecond
    private var windowStart: TimeInterval?
    private var total: Double = 0
    private var count = 0
    /// Totals over the whole scan, for the processing report.
    private(set) var passes = 0
    private(set) var totalTime: Double = 0
    private(set) var slowdowns = 0

    /// Seconds between passes at the current rate.
    var interval: TimeInterval { 1 / passesPerSecond }

    /// Records one pass's main-thread time (seconds) at time `now`; returns what changed, if anything.
    mutating func record(_ seconds: Double, at now: TimeInterval) -> Change? {
        passes += 1
        totalTime += seconds
        let start = windowStart ?? now
        windowStart = start
        total += seconds
        count += 1
        guard now - start >= CoverageOverlayLimits.budgetWindow else { return nil }
        let average: Double = total / Double(count)
        windowStart = now
        total = 0
        count = 0
        let lowest = CoverageOverlayLimits.minPassesPerSecond
        let highest = CoverageOverlayLimits.maxPassesPerSecond
        if average > CoverageOverlayLimits.mainThreadBudget && passesPerSecond > lowest {
            passesPerSecond = max(lowest, passesPerSecond / 2)
            slowdowns += 1
            return .slowed(average: average, passesPerSecond: passesPerSecond)
        }
        if average < CoverageOverlayLimits.restoreBelow && passesPerSecond < highest {
            passesPerSecond = min(highest, passesPerSecond * CoverageOverlayLimits.restoreFactor)
            return .restored(average: average, passesPerSecond: passesPerSecond)
        }
        return nil
    }
}
