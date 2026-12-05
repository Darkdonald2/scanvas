import Foundation
import simd

// Compare two scans (plan F3). Plain Foundation + simd, so it is tested on its own by Tests/ScanCompare/main.swift
// (compiled with SurfaceIndex.swift, Quantities.swift and PlanModel.swift).
//
// Scan A is the reference ("first"), scan B is the one coloured by change ("second"). Both are ARKit meshes: metres,
// Y up (gravity), so the unknown is a turn about Y plus a shift. The result maps B's coordinates into A's.
//
// Automatic alignment:
//  1. floor height of each (Quantities' area-weighted height histogram) gives the vertical shift;
//  2. the main wall directions (histogram of the horizontal normal direction of near-vertical faces, folded to
//     0…90°) give candidate turns: four per pair of directions, for a rectangular room;
//  3. for each turn, the plan views of the walls (10 cm cells or coarser) are cross-correlated for the shift;
//  4. each candidate gets a short point-to-plane ICP (turn about Y + shift only) and is scored by the share of
//     B's non-floor, non-ceiling samples lying within 5 cm of A;
//  5. the best is refined (ICP down to 2 cm), then a full 6-degree ICP is tried and kept only if it fits clearly
//     better and stays within 2° of level.
// When the second-best distinct candidate scores almost as well (a symmetric room), the verdict is "uncertain" and
// the app asks for three matching points instead of guessing.
//
// Distances: each A triangle centre stands for a disc of the triangle's area, in the plane given by the normals of
// the triangles within 5 cm averaged (single small triangles tilt with LiDAR noise). A point's distance is to the
// disc of the nearest A centre within 6 cm: exact on flat surfaces, a few millimetres off on curved ones and at
// edges. From 6 to 12 cm the nearest centre of a 3 cm thinned set is used, and from 12 to 30 cm that of a 30 cm
// grid over the same set (about ±2 cm). Beyond 30 cm a point is "changed" when it lies inside the area and height
// the first scan covered (a new object), and has "no counterpart" otherwise (a part the first scan never reached).

/// Thresholds of the comparison, in one place.
enum CompareLimits {
    /// Closer than this to the first scan: unchanged (green). Metres.
    static let unchanged: Float = 0.02
    /// Up to this: a small difference (amber); beyond: changed (red).
    static let changed: Float = 0.05
    /// No surface of the first scan within this distance: no counterpart (grey).
    static let noCounterpart: Float = 0.30

    /// The share of the second scan's samples within 5 cm of the first needed for "good"...
    static let goodFit: Float = 0.5
    /// ... and below which the alignment has failed.
    static let failedFit: Float = 0.2
    /// Automatic alignment: the best candidate's score (share of wall and furniture samples within 5 cm) needed.
    static let minFeatureScore: Float = 0.35
    /// The second-best distinct candidate scoring within this of the best makes the result uncertain.
    static let ambiguityMargin: Float = 0.05
    /// Two candidates are distinct when they place some corner of the second scan this far apart (metres).
    static let distinctPose: Float = 0.15
    /// The full 6-degree refinement is kept only within this tilt from level (radians, 2°) ...
    static let maxTilt: Float = 2 * Float.pi / 180
    /// ... and only when it puts at least this much more of the second scan within 2 cm.
    static let tiltGain: Float = 0.01

    /// Sample spacing (one triangle centre per cube of this size, metres).
    static let sampleVoxel: Float = 0.03
    /// At most this many samples of the second scan (fitness, removed-surface check).
    static let maxSamples = 200_000
    /// Samples used for the ICP of each candidate, for scoring candidates, and for the final ICP.
    static let candidateSamples = 4_000
    static let scoreSamples = 10_000
    static let fineSamples = 50_000
    /// Fewer usable samples than this in either scan: nothing to align.
    static let minSamples = 200
    /// A normal with |y| below this is a wall-like face; above `flatNormalY`, a floor-like one.
    static let wallNormalY: Float = 0.3
    static let flatNormalY: Float = 0.9
    /// Floor and ceiling samples (this close to their heights) are left out of the candidate score.
    static let levelBand: Float = 0.1
    /// Plan-view cell for the wall cross-correlation (grown for large spaces).
    static let planCell: Float = 0.1
    static let planCellsAcross: Float = 80
    static let maxPlanPairs = 6_000_000
    /// Removed surfaces are only counted where the second scan has surface all around (plan cells of this size).
    static let footprintCell: Float = 0.2
}

enum CompareVerdict: String, Codable {
    case good, uncertain, failed
}

/// How scan B ended up aligned.
enum AlignMethod: String, Codable {
    case automatic, manual, saved
}

/// Classes of B's vertices, by distance to A.
enum ChangeClass: UInt8, CaseIterable {
    case unchanged = 0, minor, changed, noCounterpart

    var rgb: SIMD3<UInt8> {
        switch self {
        case .unchanged: return SIMD3<UInt8>(70, 190, 95)
        case .minor: return SIMD3<UInt8>(245, 175, 40)
        case .changed: return SIMD3<UInt8>(225, 60, 50)
        case .noCounterpart: return SIMD3<UInt8>(135, 135, 140)
        }
    }

    static func of(distance: Float?) -> ChangeClass {
        guard let d = distance else { return .noCounterpart }
        let a = abs(d)
        if a < CompareLimits.unchanged { return .unchanged }
        if a <= CompareLimits.changed { return .minor }
        if a <= CompareLimits.noCounterpart { return .changed }
        return .noCounterpart
    }
}

/// Triangle centres with unit normals, one per small cube (an even spread over the surface).
struct SurfaceSamples {
    var points: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    /// Spacing of the samples (metres); larger than the voxel when they were thinned to the cap.
    var spacing: Float = CompareLimits.sampleVoxel

    var count: Int { points.count }

    init() {}

    init(points: [SIMD3<Float>], normals: [SIMD3<Float>], spacing: Float) {
        self.points = points
        self.normals = normals
        self.spacing = spacing
    }

    /// Skips bad indices, non-finite corners and zero-area triangles.
    init(positions: [SIMD3<Float>], indices: [UInt32], voxel: Float, cap: Int) {
        let n = positions.count
        let tris = indices.count / 3
        var seen = Set<Int64>()
        for t in 0..<tris {
            let ia = Int(indices[3 * t]), ib = Int(indices[3 * t + 1]), ic = Int(indices[3 * t + 2])
            if ia >= n || ib >= n || ic >= n { continue }
            let a = positions[ia], b = positions[ib], c = positions[ic]
            let cr: SIMD3<Float> = simd_cross(b - a, c - a)
            let len = simd_length(cr)
            guard len > 1e-8, len.isFinite else { continue }
            let centre: SIMD3<Float> = (a + b + c) / 3
            guard ScanCompare.usable(centre) else { continue }
            let kx = Int(floor(centre.x / voxel)), ky = Int(floor(centre.y / voxel)), kz = Int(floor(centre.z / voxel))
            guard seen.insert(SpatialGrid.key(kx, ky, kz)).inserted else { continue }
            points.append(centre)
            normals.append(cr / len)
        }
        spacing = voxel
        if points.count > cap {
            let thinned = strided(cap)
            self = thinned
        }
    }

    /// At most `maxCount` samples, evenly through the list.
    func strided(_ maxCount: Int) -> SurfaceSamples {
        guard points.count > maxCount, maxCount > 0 else { return self }
        let step = Double(points.count) / Double(maxCount)
        var out = SurfaceSamples()
        out.points.reserveCapacity(maxCount)
        out.normals.reserveCapacity(maxCount)
        for k in 0..<maxCount {
            let i = min(points.count - 1, Int(Double(k) * step))
            out.points.append(points[i])
            out.normals.append(normals[i])
        }
        out.spacing = spacing * Float(step).squareRoot()
        return out
    }

    func filtered(_ keep: (Int) -> Bool) -> SurfaceSamples {
        var out = SurfaceSamples()
        out.spacing = spacing
        for i in points.indices where keep(i) {
            out.points.append(points[i])
            out.normals.append(normals[i])
        }
        return out
    }

    func transformed(_ m: simd_float4x4) -> SurfaceSamples {
        let r = ScanCompare.rotationPart(m)
        var out = SurfaceSamples()
        out.spacing = spacing
        out.points = points.map { ScanCompare.apply(m, $0) }
        out.normals = normals.map { r * $0 }
        return out
    }
}

/// Share of samples close to the reference surface after aligning.
struct CompareFit: Equatable {
    var within2: Float = 0
    var within5: Float = 0
    /// Root mean square distance of the samples within 5 cm (metres).
    var rms: Float = 0
    var samples = 0
}

/// One candidate of the automatic search, after its short ICP (kept for the report and the test).
struct AlignCandidate {
    var yaw: Float
    var pose: simd_float4x4
    var score: Float
}

struct AlignmentResult {
    /// Maps the second scan's coordinates into the first's.
    var transform: simd_float4x4 = matrix_identity_float4x4
    var fit = CompareFit()
    var verdict: CompareVerdict = .failed
    /// One sentence for the screen.
    var reason: String = ""
    var method: AlignMethod = .automatic
    /// Automatic: the best and second-best distinct candidate scores (nil when there was no second).
    var bestScore: Float = 0
    var secondScore: Float?
    var candidates: [AlignCandidate] = []
    /// True when the final 6-degree refinement was kept (the scans were tilted against each other).
    var tilted = false

    /// Turn about Y in radians (B into A), for the report.
    var yaw: Float { ScanCompare.yaw(of: transform) }

    static func failed(_ reason: String, method: AlignMethod) -> AlignmentResult {
        var r = AlignmentResult()
        r.reason = reason
        r.method = method
        return r
    }
}

/// B's vertices by class, with the areas, and A's surfaces that have nothing of B near them.
struct ChangeMap {
    /// Per vertex of B: ChangeClass raw value.
    var classes: [UInt8] = []
    /// Per vertex of B: signed distance to A (metres; positive on the side A's faces point to); infinity when over
    /// 30 cm away inside the area A covered (changed); nan without counterpart.
    var distances: [Float] = []
    /// Per class (ChangeClass order): number of vertices and surface area of B (m², a third of each triangle per corner).
    var counts: [Int] = [0, 0, 0, 0]
    var areas: [Float] = [0, 0, 0, 0]
    /// Surface of A with nothing of B within 5 cm, inside the area B covers (removed, or not scanned again). m².
    var removedArea: Float = 0
    /// Triangles of A counted in `removedArea`.
    var removedCount = 0

    func colours() -> [SIMD3<UInt8>] {
        classes.map { (ChangeClass(rawValue: $0) ?? .noCounterpart).rgb }
    }
}

/// Everything prepared once for a pair of scans; aligning and classifying use it. Build it off the main thread.
final class ScanComparison {
    /// A as the ICP sees it (the shared target, as the camera refiner builds it).
    let targetA: SurfaceTarget
    /// The same centres and grids with smoothed normals, for measuring distances.
    let measureA: SurfaceTarget
    /// Where the first scan has surface all around in plan, and its height range: beyond 30 cm from A, a point of
    /// B inside both is new (red), outside is not covered by A (grey).
    let footprintA: Footprint
    let coveredLow: Float
    let coveredHigh: Float
    /// A's centres thinned to one per 3 cm, searchable up to 30 cm.
    let wideA: SpatialGrid
    let samplesA: SurfaceSamples
    let samplesB: SurfaceSamples
    private let positionsA: [SIMD3<Float>]
    private let indicesA: [UInt32]
    let floorA: Float?
    let floorB: Float?
    let ceilingA: Float?
    let ceilingB: Float?

    /// Nil when either scan has too little surface to compare.
    init?(positionsA: [SIMD3<Float>], indicesA: [UInt32], positionsB: [SIMD3<Float>], indicesB: [UInt32]) {
        let sb = SurfaceSamples(positions: positionsB, indices: indicesB, voxel: CompareLimits.sampleVoxel,
                                cap: CompareLimits.maxSamples)
        guard sb.count >= CompareLimits.minSamples else { return nil }
        guard ScanCompare.validIndices(positionsA, indicesA) else { return nil }
        let target = SurfaceTarget(positions: positionsA, indices: indicesA, keepRadii: true)
        guard target.mediumIndices.count >= CompareLimits.minSamples else { return nil }
        var wide = SpatialGrid(cell: CompareLimits.noCounterpart)
        var pa: [SIMD3<Float>] = []
        var na: [SIMD3<Float>] = []
        pa.reserveCapacity(target.mediumIndices.count)
        na.reserveCapacity(target.mediumIndices.count)
        for i in target.mediumIndices {
            let p = target.centres[Int(i)]
            wide.insert(i, p)
            pa.append(p)
            na.append(target.normals[Int(i)])
        }
        let sa = SurfaceSamples(points: pa, normals: na, spacing: CompareLimits.sampleVoxel)
        let la = ScanCompare.levels(sa)
        let lb = ScanCompare.levels(sb)
        var measure = target
        measure.normals = ScanCompare.smoothedNormals(target, radius: 0.05)
        let ys = pa.map { $0.y }.sorted()
        let low: Float = la.floor ?? ys[ys.count / 50]
        let high: Float = la.ceiling ?? ys[ys.count - 1 - ys.count / 50]
        targetA = target
        measureA = measure
        footprintA = Footprint(pa, cell: CompareLimits.footprintCell)
        coveredLow = low - 0.1
        coveredHigh = max(high, low) + 0.1
        wideA = wide
        samplesA = sa
        samplesB = sb
        self.positionsA = positionsA
        self.indicesA = indicesA
        floorA = la.floor
        ceilingA = la.ceiling
        floorB = lb.floor
        ceilingB = lb.ceiling
    }

    // MARK: Distances

    /// Signed distance from a point (A's coordinates) to A's surface, nil beyond 30 cm. See the file comment.
    func distance(_ p: SIMD3<Float>) -> Float? {
        if let d = ScanCompare.discDistance(p, grid: measureA.fine, target: measureA, maxDist: 0.06) { return d }
        if let j = measureA.medium.nearest(p, maxDist: 0.12, in: measureA.centres) {
            return ScanCompare.signedEuclid(p, j, measureA)
        }
        if let j = wideA.nearest(p, maxDist: CompareLimits.noCounterpart, in: measureA.centres) {
            return ScanCompare.signedEuclid(p, j, measureA)
        }
        return nil
    }

    /// True when `p` (A's coordinates) lies in the plan area and height range the first scan covered.
    func covered(_ p: SIMD3<Float>) -> Bool {
        p.y >= coveredLow && p.y <= coveredHigh && footprintA.inside(p)
    }

    /// Shares of B's samples within 2 and 5 cm of A with B moved by `pose`.
    func fitness(_ pose: simd_float4x4, samples: SurfaceSamples? = nil) -> CompareFit {
        let s = samples ?? samplesB
        guard s.count > 0 else { return CompareFit() }
        var n2 = 0, n5 = 0
        var sum: Double = 0
        for q in s.points {
            let p = ScanCompare.apply(pose, q)
            guard let d = ScanCompare.discDistance(p, grid: measureA.fine, target: measureA, maxDist: 0.06) else { continue }
            let a = abs(d)
            if a < CompareLimits.unchanged { n2 += 1 }
            if a <= CompareLimits.changed {
                n5 += 1
                sum += Double(a * a)
            }
        }
        var f = CompareFit()
        f.samples = s.count
        f.within2 = Float(n2) / Float(s.count)
        f.within5 = Float(n5) / Float(s.count)
        f.rms = n5 > 0 ? Float((sum / Double(n5)).squareRoot()) : 0
        return f
    }

    // MARK: Automatic alignment

    func alignAutomatically(progress: (Double, String) -> Void = { _, _ in }) -> AlignmentResult {
        progress(0.02, NSLocalizedString("Finding floors and walls", comment: ""))
        let dyGuess: Float
        if let fa = floorA, let fb = floorB {
            dyGuess = fa - fb
        } else {
            dyGuess = ScanCompare.lowY(samplesA) - ScanCompare.lowY(samplesB)
        }
        let dirA = ScanCompare.wallDirections(samplesA)
        let dirB = ScanCompare.wallDirections(samplesB)
        let yaws = ScanCompare.candidateYaws(dirA, dirB)

        // Candidate score: B's samples that are not floor or ceiling (walls, furniture, doors).
        let fb = floorB, cb = ceilingB
        let band = CompareLimits.levelBand
        let features = samplesB.filtered { i in
            let n = samplesB.normals[i]
            guard abs(n.y) >= CompareLimits.flatNormalY else { return true }
            let y = samplesB.points[i].y
            if let f = fb, abs(y - f) < band { return false }
            if let c = cb, abs(y - c) < band { return false }
            return true
        }
        let scoreSet = (features.count >= CompareLimits.minSamples ? features : samplesB).strided(CompareLimits.scoreSamples)
        let icpSet = samplesB.strided(CompareLimits.candidateSamples)

        // Plan views of the walls.
        let wallA = ScanCompare.planPoints(samplesA, transform: matrix_identity_float4x4)
        let wallB0 = ScanCompare.planPoints(samplesB, transform: matrix_identity_float4x4)
        guard wallA.count >= 20, wallB0.count >= 20 else {
            return .failed(NSLocalizedString("Too few walls in one of the scans to line them up. Align by hand instead.", comment: ""), method: .automatic)
        }
        let cell = ScanCompare.planCell(wallA, wallB0)
        let occA = PlanOccupancy(wallA, cell: cell)

        var candidates: [AlignCandidate] = []
        let ladder: [(Float, Int)] = [(0.5, 6), (0.25, 6), (0.12, 6), (0.06, 6)]
        for (k, yaw) in yaws.enumerated() {
            let rot = ScanCompare.yawMatrix(yaw)
            let wallB = ScanCompare.planPoints(samplesB, transform: rot)
            let occB = PlanOccupancy(wallB, cell: cell)
            let shifts = PlanOccupancy.bestShifts(occA, occB, count: 2)
            for shift in shifts {
                let move = SIMD3<Float>(shift.x, dyGuess, shift.y)
                let start = ICPMath.translation(move) * rot
                guard let pose = ScanCompare.icp(icpSet.points, start: start, target: targetA, ladder: ladder, full: false) else {
                    continue
                }
                let score = fitness(pose, samples: scoreSet).within5
                candidates.append(AlignCandidate(yaw: yaw, pose: pose, score: score))
            }
            progress(0.05 + 0.65 * Double(k + 1) / Double(yaws.count), NSLocalizedString("Trying positions", comment: ""))
        }
        candidates.sort { $0.score > $1.score }
        guard let best = candidates.first else {
            var r = AlignmentResult.failed(NSLocalizedString("The scans could not be lined up. Align by hand instead.", comment: ""), method: .automatic)
            r.candidates = candidates
            return r
        }
        let corners = ScanCompare.corners(samplesB)
        let second = candidates.dropFirst().first { ScanCompare.poseGap(best.pose, $0.pose, corners) > CompareLimits.distinctPose }

        progress(0.75, NSLocalizedString("Refining", comment: ""))
        let refined = refine(from: best.pose, ladder: ScanCompare.fineLadder)
        progress(0.98, NSLocalizedString("Checking", comment: ""))
        var result = AlignmentResult()
        result.method = .automatic
        result.candidates = candidates
        result.bestScore = best.score
        result.secondScore = second?.score
        guard let r = refined else {
            result.reason = NSLocalizedString("The scans could not be lined up. Align by hand instead.", comment: "")
            return result
        }
        result.transform = r.pose
        result.fit = r.fit
        result.tilted = r.tilted
        let v = ScanCompare.verdict(fit: r.fit, best: best.score, second: second?.score, manual: false)
        result.verdict = v.0
        result.reason = v.1
        progress(1, NSLocalizedString("Done", comment: ""))
        return result
    }

    /// Final ICP from `start`: turn about Y + shift, then a 6-degree pass kept only if it clearly helps and stays level.
    func refine(from start: simd_float4x4, ladder: [(Float, Int)]) -> (pose: simd_float4x4, fit: CompareFit, tilted: Bool)? {
        let pts = samplesB.strided(CompareLimits.fineSamples).points
        guard let level = ScanCompare.icp(pts, start: start, target: targetA, ladder: ladder, full: false) else { return nil }
        let levelFit = fitness(level)
        let tiltLadder: [(Float, Int)] = [(0.06, 6), (0.03, 8), (0.02, 8)]
        if let free = ScanCompare.icp(pts, start: level, target: targetA, ladder: tiltLadder, full: true),
           ScanCompare.tilt(of: free) <= CompareLimits.maxTilt {
            let freeFit = fitness(free)
            if freeFit.within2 >= levelFit.within2 + CompareLimits.tiltGain {
                return (free, freeFit, true)
            }
        }
        return (level, levelFit, false)
    }

    // MARK: Manual alignment

    /// From matching points tapped on A and on B (same order; at least 2, the app asks for 3): a level fit (turn
    /// about Y + shift: gravity is known, and a free fit would tilt with every centimetre of tapping error), then ICP.
    func alignManually(pointsA: [SIMD3<Float>], pointsB: [SIMD3<Float>]) -> AlignmentResult {
        guard pointsA.count == pointsB.count, pointsA.count >= 2 else {
            return .failed(NSLocalizedString("Tap the same number of points (at least 2) on each scan.", comment: ""), method: .manual)
        }
        guard let start = ScanCompare.levelFit(from: pointsB, to: pointsA) else {
            return .failed(NSLocalizedString("The points are too close together. Pick points further apart (corners work best).", comment: ""), method: .manual)
        }
        var worst: Float = 0
        for i in pointsB.indices {
            worst = max(worst, simd_distance(ScanCompare.apply(start, pointsB[i]), pointsA[i]))
        }
        guard worst <= 0.5 else {
            return .failed(String(format: NSLocalizedString("The points do not match each other (one is %lld cm off). Check the order and try again.", comment: ""), Int(worst * 100)), method: .manual)
        }
        return alignFrom(start, method: .manual)
    }

    /// ICP from a known start (manual points or a saved alignment), then the verdict.
    func alignFrom(_ start: simd_float4x4, method: AlignMethod) -> AlignmentResult {
        let ladder: [(Float, Int)] = method == .saved ? [(0.06, 6), (0.03, 8), (0.02, 8)] : ScanCompare.manualLadder
        guard let r = refine(from: start, ladder: ladder) else {
            var out = AlignmentResult.failed(NSLocalizedString("The scans do not overlap where the points put them.", comment: ""), method: method)
            out.transform = start
            out.fit = fitness(start)
            return out
        }
        var out = AlignmentResult()
        out.method = method
        out.transform = r.pose
        out.fit = r.fit
        out.tilted = r.tilted
        let v = ScanCompare.verdict(fit: r.fit, best: 1, second: nil, manual: true)
        out.verdict = v.0
        out.reason = v.1
        return out
    }

    // MARK: Changes

    /// Classifies every vertex of B (moved by `transform`) by its distance to A, in chunks on all cores, and
    /// measures A's surfaces that have nothing of B near them. `progress` is called on the calling thread.
    func changes(positionsB: [SIMD3<Float>], indicesB: [UInt32], transform: simd_float4x4,
                 progress: (Double) -> Void = { _ in }) -> ChangeMap {
        var map = ChangeMap()
        let n = positionsB.count
        guard n > 0 else { return map }
        var classes = [UInt8](repeating: ChangeClass.noCounterpart.rawValue, count: n)
        var dists = [Float](repeating: .nan, count: n)
        let chunk = 16_384
        let chunks = (n + chunk - 1) / chunk
        let batch = 8
        var first = 0
        while first < chunks {
            let last = min(chunks, first + batch)
            let base = first
            classes.withUnsafeMutableBufferPointer { cbuf in
                dists.withUnsafeMutableBufferPointer { dbuf in
                    guard let cp = cbuf.baseAddress, let dp = dbuf.baseAddress else { return }
                    DispatchQueue.concurrentPerform(iterations: last - base) { k in
                        let from = (base + k) * chunk
                        let to = min(n, from + chunk)
                        for i in from..<to {
                            let q = positionsB[i]
                            guard ScanCompare.usable(q) else { continue }
                            let p = ScanCompare.apply(transform, q)
                            let d = self.distance(p)
                            var cls = ChangeClass.of(distance: d)
                            if d == nil && self.covered(p) { cls = .changed }
                            cp[i] = cls.rawValue
                            dp[i] = d ?? (cls == .changed ? .infinity : .nan)
                        }
                    }
                }
            }
            first = last
            progress(0.8 * Double(first) / Double(chunks))
        }
        // Areas: a third of each triangle to each corner's class.
        let tris = indicesB.count / 3
        for t in 0..<tris {
            let ia = Int(indicesB[3 * t]), ib = Int(indicesB[3 * t + 1]), ic = Int(indicesB[3 * t + 2])
            if ia >= n || ib >= n || ic >= n { continue }
            let cr: SIMD3<Float> = simd_cross(positionsB[ib] - positionsB[ia], positionsB[ic] - positionsB[ia])
            let third: Float = simd_length(cr) / 6
            guard third.isFinite else { continue }
            map.areas[Int(classes[ia])] += third
            map.areas[Int(classes[ib])] += third
            map.areas[Int(classes[ic])] += third
        }
        for c in classes { map.counts[Int(c)] += 1 }
        map.classes = classes
        map.distances = dists
        progress(0.85)
        let removed = removedSurface(transform: transform)
        map.removedArea = removed.area
        map.removedCount = removed.count
        progress(1)
        return map
    }

    /// A's triangles with no B sample within 5 cm, counted only where B has surface all around in plan (so the
    /// part of the room the second scan did not reach is not reported).
    func removedSurface(transform: simd_float4x4) -> (area: Float, count: Int) {
        let b = samplesB.transformed(transform)
        guard b.count > 0 else { return (0, 0) }
        let radius: Float = b.spacing * 0.8
        let targetB = SurfaceTarget(points: b.points, normals: b.normals, radius: radius)
        let footprint = Footprint(b.points, cell: CompareLimits.footprintCell)
        let tris = indicesA.count / 3
        let stride = max(1, tris / 400_000)
        var area: Float = 0
        var count = 0
        let n = positionsA.count
        for t in Swift.stride(from: 0, to: tris, by: stride) {
            let ia = Int(indicesA[3 * t]), ib = Int(indicesA[3 * t + 1]), ic = Int(indicesA[3 * t + 2])
            if ia >= n || ib >= n || ic >= n { continue }
            let pa = positionsA[ia], pb = positionsA[ib], pc = positionsA[ic]
            let centre: SIMD3<Float> = (pa + pb + pc) / 3
            guard ScanCompare.usable(centre), footprint.inside(centre) else { continue }
            if let d = ScanCompare.discDistance(centre, grid: targetB.fine, target: targetB, maxDist: 0.06),
               abs(d) <= CompareLimits.changed { continue }
            let cr: SIMD3<Float> = simd_cross(pb - pa, pc - pa)
            let a: Float = simd_length(cr) / 2
            guard a.isFinite else { continue }
            area += a * Float(stride)
            count += stride
        }
        return (area, count)
    }
}

/// Occupied plan cells (X, Z) of a set of points.
struct PlanOccupancy {
    var origin: SIMD2<Float>
    var cell: Float
    var width: Int
    var depth: Int
    var cells: [SIMD2<Int32>] = []

    init(_ points: [SIMD2<Float>], cell: Float) {
        self.cell = cell
        var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
        for p in points { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        if points.isEmpty { lo = .zero; hi = .zero }
        origin = lo
        let span: SIMD2<Float> = (hi - lo) / cell
        width = Int(min(span.x, 100_000)) + 1
        depth = Int(min(span.y, 100_000)) + 1
        var seen = Set<Int64>()
        for p in points {
            let q: SIMD2<Float> = (p - lo) / cell
            let x = Int32(min(Float(width - 1), max(0, q.x)))
            let z = Int32(min(Float(depth - 1), max(0, q.y)))
            let key = Int64(x) << 32 | Int64(z)
            if seen.insert(key).inserted { cells.append(SIMD2<Int32>(x, z)) }
        }
    }

    /// The shifts (metres, X and Z) that put most of B's cells onto A's, best first, at least 3 cells apart.
    /// Votes for every pair of occupied cells, then a 3×3 blur so a wall one cell off still counts.
    static func bestShifts(_ a: PlanOccupancy, _ b: PlanOccupancy, count: Int) -> [SIMD2<Float>] {
        let w = a.width + b.width - 1
        let h = a.depth + b.depth - 1
        guard w > 0, h > 0, !a.cells.isEmpty, !b.cells.isEmpty else { return [] }
        let x0 = Int32(b.width - 1), z0 = Int32(b.depth - 1)
        var votes = [Float](repeating: 0, count: w * h)
        for ca in a.cells {
            for cb in b.cells {
                let x = Int(ca.x - cb.x + x0)
                let z = Int(ca.y - cb.y + z0)
                votes[z * w + x] += 1
            }
        }
        var blurred = [Float](repeating: 0, count: w * h)
        let kernel: [Float] = [1, 2, 1]
        for z in 0..<h {
            for x in 0..<w {
                var sum: Float = 0
                for dz in -1...1 {
                    let zz = z + dz
                    if zz < 0 || zz >= h { continue }
                    for dx in -1...1 {
                        let xx = x + dx
                        if xx < 0 || xx >= w { continue }
                        sum += votes[zz * w + xx] * kernel[dx + 1] * kernel[dz + 1]
                    }
                }
                blurred[z * w + x] = sum
            }
        }
        var order = Array(0..<(w * h)).filter { blurred[$0] > 0 }
        order.sort { blurred[$0] > blurred[$1] }
        var picked: [Int] = []
        for i in order {
            let x = i % w, z = i / w
            var near = false
            for j in picked {
                if abs(j % w - x) <= 3 && abs(j / w - z) <= 3 { near = true; break }
            }
            if near { continue }
            picked.append(i)
            if picked.count >= count { break }
        }
        return picked.map { i in
            let kx = Float(i % w - Int(x0))
            let kz = Float(i / w - Int(z0))
            let k = SIMD2<Float>(kx, kz) * a.cell
            return a.origin - b.origin + k
        }
    }
}

/// Plan cells where a scan has surface, eroded by one cell so its edges do not count.
struct Footprint {
    let cell: Float
    private var inner = Set<Int64>()

    init(_ points: [SIMD3<Float>], cell: Float) {
        self.cell = cell
        var all = Set<Int64>()
        for p in points { all.insert(Self.key(p, cell)) }
        for k in all {
            let x = Int32(truncatingIfNeeded: k >> 32), z = Int32(truncatingIfNeeded: k)
            var full = true
            for dx: Int32 in -1...1 {
                for dz: Int32 in -1...1 where !all.contains(Self.key(x + dx, z + dz)) { full = false }
            }
            if full { inner.insert(k) }
        }
    }

    static func key(_ x: Int32, _ z: Int32) -> Int64 { Int64(x) << 32 | Int64(UInt32(bitPattern: z)) }

    static func key(_ p: SIMD3<Float>, _ cell: Float) -> Int64 {
        let x = Int32(max(-1e6, min(1e6, floor(p.x / cell))))
        let z = Int32(max(-1e6, min(1e6, floor(p.z / cell))))
        return key(x, z)
    }

    func inside(_ p: SIMD3<Float>) -> Bool { inner.contains(Self.key(p, cell)) }
}

extension SurfaceTarget {
    /// A target made of sample points with normals, each standing for a disc of `radius`; only `fine` is filled.
    init(points: [SIMD3<Float>], normals: [SIMD3<Float>], radius: Float) {
        self.init()
        centres = points
        self.normals = normals
        radii = [Float](repeating: radius, count: points.count)
        for (i, p) in points.enumerated() { fine.insert(Int32(i), p) }
    }
}

// MARK: - Pieces

enum ScanCompare {
    /// ICP stages after the automatic search, and after hand-picked points (which can be 10 to 20 cm off).
    static let fineLadder: [(Float, Int)] = [(0.12, 6), (0.06, 10), (0.03, 10), (0.02, 10)]
    static let manualLadder: [(Float, Int)] = [(0.5, 6), (0.25, 6), (0.12, 8), (0.06, 10), (0.03, 10), (0.02, 10)]

    static func usable(_ p: SIMD3<Float>) -> Bool {
        p.x.isFinite && p.y.isFinite && p.z.isFinite && abs(p.x) < 1e5 && abs(p.y) < 1e5 && abs(p.z) < 1e5
    }

    static func validIndices(_ positions: [SIMD3<Float>], _ indices: [UInt32]) -> Bool {
        let n = UInt32(truncatingIfNeeded: positions.count)
        guard !indices.isEmpty, indices.count % 3 == 0 else { return false }
        for i in indices where i >= n { return false }
        for p in positions where !usable(p) { return false }
        return true
    }

    static func apply(_ m: simd_float4x4, _ p: SIMD3<Float>) -> SIMD3<Float> {
        let q = m * SIMD4<Float>(p, 1)
        return SIMD3<Float>(q.x, q.y, q.z)
    }

    static func rotationPart(_ m: simd_float4x4) -> simd_float3x3 {
        let c0 = SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z)
        let c1 = SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z)
        let c2 = SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        return simd_float3x3(c0, c1, c2)
    }

    /// A turn about +Y by `yaw`, counted from +X toward +Z in the floor plane (so a direction at angle a in X/Z,
    /// a = atan2(z, x), ends up at a + yaw).
    static func yawMatrix(_ yaw: Float) -> simd_float4x4 {
        let c = cos(yaw), s = sin(yaw)
        var m = matrix_identity_float4x4
        m.columns.0 = SIMD4<Float>(c, 0, s, 0)
        m.columns.2 = SIMD4<Float>(-s, 0, c, 0)
        return m
    }

    /// The yaw (same convention as `yawMatrix`) of a transform.
    static func yaw(of m: simd_float4x4) -> Float {
        atan2(m.columns.0.z, m.columns.0.x)
    }

    /// Angle between the transform's up direction and straight up (radians).
    static func tilt(of m: simd_float4x4) -> Float {
        let up = SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z)
        let len = simd_length(up)
        guard len > 0 else { return .pi }
        return acos(max(-1, min(1, up.y / len)))
    }

    static func signedEuclid(_ p: SIMD3<Float>, _ j: Int, _ target: SurfaceTarget) -> Float {
        let d: SIMD3<Float> = p - target.centres[j]
        let len = simd_length(d)
        return simd_dot(target.normals[j], d) < 0 ? -len : len
    }

    /// Distance from `p` to the disc (the triangle patch) of the nearest centre in `grid` within `maxDist`, signed
    /// by its normal. Nil when no centre is that close.
    static func discDistance(_ p: SIMD3<Float>, grid: SpatialGrid, target: SurfaceTarget, maxDist: Float) -> Float? {
        guard let k = grid.nearest(p, maxDist: maxDist, in: target.centres) else { return nil }
        let d: SIMD3<Float> = p - target.centres[k]
        let d2 = simd_length_squared(d)
        let perp = simd_dot(target.normals[k], d)
        let along2 = max(0, d2 - perp * perp)
        let radius: Float = target.radii.count == target.centres.count ? target.radii[k] : 0
        let out = max(0, along2.squareRoot() - radius)
        let dist = (perp * perp + out * out).squareRoot()
        return perp < 0 ? -dist : dist
    }

    /// Each centre's normal averaged (area-weighted) with those of the centres within `radius` (at most the fine
    /// cell, 6 cm) that face within about 45° of it. Runs on all cores.
    static func smoothedNormals(_ t: SurfaceTarget, radius: Float) -> [SIMD3<Float>] {
        var out = t.normals
        let n = t.centres.count
        guard n > 0, t.normals.count == n else { return out }
        let cell = t.fine.cell
        let r2 = radius * radius
        let weighted = t.radii.count == n
        let chunk = 16_384
        let chunks = (n + chunk - 1) / chunk
        out.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: chunks) { k in
                let from = k * chunk
                let to = min(n, from + chunk)
                for i in from..<to {
                    let p = t.centres[i], ni = t.normals[i]
                    let cx = Int(floor(p.x / cell)), cy = Int(floor(p.y / cell)), cz = Int(floor(p.z / cell))
                    var sum = SIMD3<Float>(repeating: 0)
                    for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                        guard let list = t.fine.cells[SpatialGrid.key(cx + dx, cy + dy, cz + dz)] else { continue }
                        for j32 in list {
                            let j = Int(j32)
                            if simd_distance_squared(t.centres[j], p) > r2 { continue }
                            let nj = t.normals[j]
                            let dot = simd_dot(nj, ni)
                            if abs(dot) < 0.7 { continue }
                            let w: Float = weighted ? t.radii[j] * t.radii[j] : 1
                            let facing: SIMD3<Float> = dot < 0 ? -nj : nj
                            sum += facing * w
                        }
                    } } }
                    let len = simd_length(sum)
                    if len > 1e-9 { base[i] = sum / len }
                }
            }
        }
        return out
    }

    /// Floor (lowest strong peak) and ceiling (highest strong peak) of the near-horizontal samples' heights.
    static func levels(_ s: SurfaceSamples) -> (floor: Float?, ceiling: Float?) {
        var hs: [Float] = []
        for i in s.points.indices where abs(s.normals[i].y) >= CompareLimits.flatNormalY {
            hs.append(s.points[i].y)
        }
        guard hs.count >= 20 else { return (nil, nil) }
        let ones = [Float](repeating: 1, count: hs.count)
        let floorY = Quantities.lowestStrongPeak(heights: hs, areas: ones)
        let negated = hs.map { -$0 }
        let top = Quantities.lowestStrongPeak(heights: negated, areas: ones)
        let ceilingY: Float? = top.map { -$0 }
        return (floorY, ceilingY)
    }

    /// The 2nd percentile of heights (fallback for the floor).
    static func lowY(_ s: SurfaceSamples) -> Float {
        guard !s.points.isEmpty else { return 0 }
        let ys = s.points.map { $0.y }.sorted()
        return ys[ys.count / 50]
    }

    /// Main wall directions (radians, folded to 0…90°): the strongest, and a second one at least 10° away holding
    /// at least half as much. Empty when there are too few wall samples.
    static func wallDirections(_ s: SurfaceSamples) -> [Float] {
        let bins = 90
        let quarter = Float.pi / 2
        var hist = [Float](repeating: 0, count: bins)
        var total = 0
        for n in s.normals where abs(n.y) < CompareLimits.wallNormalY {
            var a = atan2(n.z, n.x).truncatingRemainder(dividingBy: quarter)
            if a < 0 { a += quarter }
            let b = min(bins - 1, max(0, Int(a / quarter * Float(bins))))
            hist[b] += 1
            total += 1
        }
        guard total >= CompareLimits.minSamples else { return [] }
        let kernel: [Float] = [1, 2, 3, 2, 1]
        var smooth = [Float](repeating: 0, count: bins)
        for i in 0..<bins {
            var sum: Float = 0
            for k in -2...2 { sum += hist[(i + k + bins) % bins] * kernel[k + 2] }
            smooth[i] = sum
        }
        func refined(_ p: Int) -> Float {
            let y0 = smooth[(p - 1 + bins) % bins], y1 = smooth[p], y2 = smooth[(p + 1) % bins]
            let denom: Float = y0 - 2 * y1 + y2
            let offset: Float = denom < 0 ? 0.5 * (y0 - y2) / denom : 0
            let a: Float = (Float(p) + 0.5 + max(-0.5, min(0.5, offset))) * quarter / Float(bins)
            return a
        }
        var p1 = 0
        for i in 0..<bins where smooth[i] > smooth[p1] { p1 = i }
        var out = [refined(p1)]
        var p2 = -1
        for i in 0..<bins {
            let gap = min(abs(i - p1), bins - abs(i - p1))
            guard gap >= 10 else { continue }
            let isPeak = smooth[i] >= smooth[(i - 1 + bins) % bins] && smooth[i] >= smooth[(i + 1) % bins]
            guard isPeak else { continue }
            if p2 < 0 || smooth[i] > smooth[p2] { p2 = i }
        }
        if p2 >= 0 && smooth[p2] >= 0.5 * smooth[p1] { out.append(refined(p2)) }
        return out
    }

    /// Turns that bring a main wall direction of B onto one of A, four each (a rectangular room); every 15° when a
    /// scan has no clear walls. Duplicates (within 2°) are dropped.
    static func candidateYaws(_ a: [Float], _ b: [Float]) -> [Float] {
        var raw: [Float] = []
        let quarter = Float.pi / 2
        if a.isEmpty || b.isEmpty {
            for k in 0..<24 { raw.append(Float(k) * Float.pi / 12) }
        } else {
            for pa in a { for pb in b { for k in 0..<4 { raw.append(pa - pb + Float(k) * quarter) } } }
        }
        var out: [Float] = []
        let twoPi = 2 * Float.pi
        for y in raw {
            var v = y.truncatingRemainder(dividingBy: twoPi)
            if v < 0 { v += twoPi }
            let dup = out.contains { o in
                let d = abs(o - v)
                return min(d, twoPi - d) < 2 * Float.pi / 180
            }
            if !dup { out.append(v) }
        }
        return out
    }

    /// Plan (X, Z) positions of the wall-like samples after `transform`.
    static func planPoints(_ s: SurfaceSamples, transform: simd_float4x4) -> [SIMD2<Float>] {
        var out: [SIMD2<Float>] = []
        for i in s.points.indices where abs(s.normals[i].y) < CompareLimits.wallNormalY {
            let p = apply(transform, s.points[i])
            out.append(SIMD2<Float>(p.x, p.z))
        }
        return out
    }

    /// Plan cell size: 10 cm, coarser for large spaces so the vote stays quick.
    static func planCell(_ a: [SIMD2<Float>], _ b: [SIMD2<Float>]) -> Float {
        func extent(_ pts: [SIMD2<Float>]) -> Float {
            var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
            var hi = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
            for p in pts { lo = simd_min(lo, p); hi = simd_max(hi, p) }
            let d: SIMD2<Float> = hi - lo
            return max(d.x, d.y)
        }
        // B may be turned, so its diagonal counts.
        let size = max(extent(a), extent(b) * 1.42)
        var cell = max(CompareLimits.planCell, size / CompareLimits.planCellsAcross)
        for _ in 0..<12 {
            let na = PlanOccupancy(a, cell: cell).cells.count
            let nb = PlanOccupancy(b, cell: cell).cells.count
            if na * nb <= CompareLimits.maxPlanPairs { break }
            cell *= 1.4
        }
        return cell
    }

    /// The 8 corners of the samples' bounding box.
    static func corners(_ s: SurfaceSamples) -> [SIMD3<Float>] {
        guard let first = s.points.first else { return [] }
        var lo = first, hi = first
        for p in s.points { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        var out: [SIMD3<Float>] = []
        for i in 0..<8 {
            let x = i & 1 == 0 ? lo.x : hi.x
            let y = i & 2 == 0 ? lo.y : hi.y
            let z = i & 4 == 0 ? lo.z : hi.z
            out.append(SIMD3<Float>(x, y, z))
        }
        return out
    }

    /// Largest distance between where two poses put the given points.
    static func poseGap(_ a: simd_float4x4, _ b: simd_float4x4, _ points: [SIMD3<Float>]) -> Float {
        var worst: Float = 0
        for p in points { worst = max(worst, simd_distance(apply(a, p), apply(b, p))) }
        return worst
    }

    static func verdict(fit: CompareFit, best: Float, second: Float?, manual: Bool) -> (CompareVerdict, String) {
        let pct = Int((fit.within5 * 100).rounded())
        if fit.within5 < CompareLimits.failedFit {
            return (.failed, String(format: NSLocalizedString("Only %lld%% of the second scan lies on the first after lining them up. Align by hand, or check these are scans of the same place.", comment: ""), pct))
        }
        if let s = second, best - s < CompareLimits.ambiguityMargin {
            return (.uncertain, NSLocalizedString("The space looks much the same in more than one position (for example a plain square room), so the automatic result may be wrong. Align by hand to be sure.", comment: ""))
        }
        if !manual && best < CompareLimits.minFeatureScore {
            return (.uncertain, NSLocalizedString("Few walls or objects line up. Check the result, or align by hand.", comment: ""))
        }
        if fit.within5 < CompareLimits.goodFit {
            return (.uncertain, String(format: NSLocalizedString("Only %lld%% of the second scan lies on the first. The result may be wrong, or much has changed.", comment: ""), pct))
        }
        return (.good, String(format: NSLocalizedString("%lld%% of the second scan lies within 5 cm of the first.", comment: ""), pct))
    }

    // MARK: ICP

    /// Point-to-plane ICP of `points` (B) onto A, down the ladder of search distances, with Huber weights.
    /// `full` false: turn about Y + shift (4 unknowns); true: all 6. Nil when too few points find a match.
    static func icp(_ points: [SIMD3<Float>], start: simd_float4x4, target: SurfaceTarget,
                    ladder: [(Float, Int)], full: Bool) -> simd_float4x4? {
        guard !points.isEmpty, !target.isEmpty else { return nil }
        var sum = SIMD3<Float>(repeating: 0)
        for p in points { sum += p }
        let mean: SIMD3<Float> = sum / Float(points.count)
        let dof = full ? 6 : 4
        let needed = max(30, points.count / 50)
        var pose = start
        for (maxDist, rounds) in ladder {
            let grid = target.grid(for: maxDist)
            let delta: Float = max(0.008, maxDist / 8)
            for _ in 0..<rounds {
                let centre = apply(pose, mean)
                var A = [Double](repeating: 0, count: dof * dof)
                var b = [Double](repeating: 0, count: dof)
                var J = [Double](repeating: 0, count: dof)
                var hits = 0
                for s in points {
                    let p = apply(pose, s)
                    guard let j = grid.nearest(p, maxDist: maxDist, in: target.centres) else { continue }
                    let n = target.normals[j]
                    let r = simd_dot(n, p - target.centres[j])
                    let ar = abs(r)
                    let weight: Float = ar < delta ? 1 : delta / ar
                    let arm = simd_cross(p - centre, n)
                    if full {
                        J[0] = Double(arm.x); J[1] = Double(arm.y); J[2] = Double(arm.z)
                        J[3] = Double(n.x); J[4] = Double(n.y); J[5] = Double(n.z)
                    } else {
                        J[0] = Double(arm.y)
                        J[1] = Double(n.x); J[2] = Double(n.y); J[3] = Double(n.z)
                    }
                    let rw = Double(r * weight), wd = Double(weight)
                    for a in 0..<dof {
                        b[a] -= J[a] * rw
                        for c in a..<dof { A[a * dof + c] += J[a] * J[c] * wd }
                    }
                    hits += 1
                }
                guard hits >= needed else { return nil }
                for a in 0..<dof { for c in 0..<a { A[a * dof + c] = A[c * dof + a] } }
                // Light damping keeps directions the surfaces don't pin down (a long corridor) from drifting.
                let turnCount = full ? 3 : 1
                var turn: Double = 0, move: Double = 0
                for a in 0..<turnCount { turn += A[a * dof + a] }
                for a in turnCount..<dof { move += A[a * dof + a] }
                turn /= Double(turnCount)
                move /= Double(dof - turnCount)
                for a in 0..<turnCount { A[a * dof + a] += 0.01 * turn + 1e-9 }
                for a in turnCount..<dof { A[a * dof + a] += 0.01 * move + 1e-9 }
                guard let x = ICPMath.solve(A, b, n: dof), x.allSatisfy({ $0.isFinite }) else { return nil }
                var omega: SIMD3<Float>
                var t: SIMD3<Float>
                if full {
                    omega = SIMD3<Float>(Float(x[0]), Float(x[1]), Float(x[2]))
                    t = SIMD3<Float>(Float(x[3]), Float(x[4]), Float(x[5]))
                } else {
                    omega = SIMD3<Float>(0, Float(x[0]), 0)
                    t = SIMD3<Float>(Float(x[1]), Float(x[2]), Float(x[3]))
                }
                let maxMove: Float = maxDist / 2
                let maxTurn: Float = maxDist > 0.1 ? 0.1 : 0.03
                let tl = simd_length(t)
                if tl > maxMove { t *= maxMove / tl }
                let ol = simd_length(omega)
                if ol > maxTurn { omega *= maxTurn / ol }
                let angle = simd_length(omega)
                let rot = angle > 1e-9 ? simd_float4x4(simd_quatf(angle: angle, axis: omega / angle)) : matrix_identity_float4x4
                pose = ICPMath.translation(centre + t) * rot * ICPMath.translation(-centre) * pose
                if angle < 1e-5 && simd_length(t) < 1e-5 { break }
            }
        }
        return pose
    }

    // MARK: Fits from matching points

    /// Turn about Y + shift taking `from` onto `to` (least squares; at least 2 pairs). Nil when the points are
    /// too close together in plan (under 20 cm apart) or the input is bad.
    static func levelFit(from: [SIMD3<Float>], to: [SIMD3<Float>]) -> simd_float4x4? {
        guard from.count == to.count, from.count >= 2 else { return nil }
        guard from.allSatisfy(usable), to.allSatisfy(usable) else { return nil }
        let n = Float(from.count)
        var cf = SIMD3<Float>(repeating: 0), ct = SIMD3<Float>(repeating: 0)
        for i in from.indices { cf += from[i]; ct += to[i] }
        cf /= n
        ct /= n
        var dotSum: Float = 0, crossSum: Float = 0, spread: Float = 0
        for i in from.indices {
            let f: SIMD3<Float> = from[i] - cf
            let t: SIMD3<Float> = to[i] - ct
            dotSum += f.x * t.x + f.z * t.z
            crossSum += f.x * t.z - f.z * t.x
            spread = max(spread, (f.x * f.x + f.z * f.z).squareRoot())
        }
        guard spread >= 0.1 else { return nil }
        let yaw = atan2(crossSum, dotSum)
        let rot = yawMatrix(yaw)
        let moved = apply(rot, cf)
        let shift: SIMD3<Float> = ct - moved
        return ICPMath.translation(shift) * rot
    }

    /// Best rigid motion taking `from` onto `to` (Horn's closed form: the quaternion is the eigenvector of the
    /// largest eigenvalue of a 4×4 symmetric matrix, found with Jacobi rotations). Needs 3 or more pairs that are
    /// not in a line; nil otherwise.
    static func hornFit(from: [SIMD3<Float>], to: [SIMD3<Float>]) -> simd_float4x4? {
        guard from.count == to.count, from.count >= 3 else { return nil }
        guard from.allSatisfy(usable), to.allSatisfy(usable) else { return nil }
        let n = Double(from.count)
        var cf = SIMD3<Double>(repeating: 0), ct = SIMD3<Double>(repeating: 0)
        for i in from.indices {
            cf += double3(from[i])
            ct += double3(to[i])
        }
        cf /= n
        ct /= n
        // Spread of the source points: two clear directions are needed (not all in a line).
        var cov = [Double](repeating: 0, count: 9)
        var s = [Double](repeating: 0, count: 9)   // S[r][c] = Σ from_r · to_c
        for i in from.indices {
            let f: SIMD3<Double> = double3(from[i]) - cf
            let t: SIMD3<Double> = double3(to[i]) - ct
            for r in 0..<3 {
                for c in 0..<3 {
                    cov[r * 3 + c] += f[r] * f[c]
                    s[r * 3 + c] += f[r] * t[c]
                }
            }
        }
        let spread = jacobiEigen(cov, n: 3).values.sorted()
        guard spread.count == 3, spread[2] > 1e-6, spread[1] > max(1e-4 * spread[2], 1e-4) else { return nil }
        let sxx = s[0], sxy = s[1], sxz = s[2]
        let syx = s[3], syy = s[4], syz = s[5]
        let szx = s[6], szy = s[7], szz = s[8]
        let nMat: [Double] = [
            sxx + syy + szz, syz - szy, szx - sxz, sxy - syx,
            syz - szy, sxx - syy - szz, sxy + syx, szx + sxz,
            szx - sxz, sxy + syx, -sxx + syy - szz, syz + szy,
            sxy - syx, szx + sxz, syz + szy, -sxx - syy + szz
        ]
        let eig = jacobiEigen(nMat, n: 4)
        guard eig.values.count == 4 else { return nil }
        var top = 0
        for i in 1..<4 where eig.values[i] > eig.values[top] { top = i }
        // Column `top` of the eigenvector matrix: (w, x, y, z).
        let w = eig.vectors[0 * 4 + top], qx = eig.vectors[1 * 4 + top]
        let qy = eig.vectors[2 * 4 + top], qz = eig.vectors[3 * 4 + top]
        let len = (w * w + qx * qx + qy * qy + qz * qz).squareRoot()
        guard len > 1e-9, len.isFinite else { return nil }
        let q = simd_quatf(ix: Float(qx / len), iy: Float(qy / len), iz: Float(qz / len), r: Float(w / len))
        let rot = simd_float4x4(q)
        let moved = apply(rot, float3(cf))
        let shift: SIMD3<Float> = float3(ct) - moved
        return ICPMath.translation(shift) * rot
    }

    static func double3(_ v: SIMD3<Float>) -> SIMD3<Double> { SIMD3<Double>(Double(v.x), Double(v.y), Double(v.z)) }
    static func float3(_ v: SIMD3<Double>) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }

    /// Eigenvalues and eigenvectors (columns of `vectors`, row-major n×n) of a symmetric n×n matrix by cyclic
    /// Jacobi rotations. Empty values when the input is not n×n or not finite.
    static func jacobiEigen(_ matrix: [Double], n: Int) -> (values: [Double], vectors: [Double]) {
        guard n > 0, matrix.count == n * n, matrix.allSatisfy({ $0.isFinite }) else { return ([], []) }
        var a = matrix
        var v = [Double](repeating: 0, count: n * n)
        for i in 0..<n { v[i * n + i] = 1 }
        for _ in 0..<100 {
            var off: Double = 0
            var scale: Double = 0
            for r in 0..<n {
                for c in 0..<n {
                    let x = a[r * n + c]
                    if r != c { off += x * x } else { scale += x * x }
                }
            }
            if off <= 1e-24 * max(scale, 1e-300) { break }
            for p in 0..<(n - 1) {
                for q in (p + 1)..<n {
                    let apq = a[p * n + q]
                    if abs(apq) < 1e-300 { continue }
                    let app = a[p * n + p], aqq = a[q * n + q]
                    let theta = (aqq - app) / (2 * apq)
                    let sign: Double = theta >= 0 ? 1 : -1
                    let t = sign / (abs(theta) + (theta * theta + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot()
                    let s = t * c
                    for k in 0..<n {
                        let akp = a[k * n + p], akq = a[k * n + q]
                        a[k * n + p] = c * akp - s * akq
                        a[k * n + q] = s * akp + c * akq
                    }
                    for k in 0..<n {
                        let apk = a[p * n + k], aqk = a[q * n + k]
                        a[p * n + k] = c * apk - s * aqk
                        a[q * n + k] = s * apk + c * aqk
                    }
                    for k in 0..<n {
                        let vkp = v[k * n + p], vkq = v[k * n + q]
                        v[k * n + p] = c * vkp - s * vkq
                        v[k * n + q] = s * vkp + c * vkq
                    }
                }
            }
        }
        var values: [Double] = []
        for i in 0..<n { values.append(a[i * n + i]) }
        return (values, v)
    }
}

// MARK: - Saved comparison (compare-<other id>.json in the second scan's folder)

/// The alignment and a short summary, so reopening a comparison skips the search. Every field is optional, so a
/// file from another version (or a damaged one) is read as far as it goes; a file without a usable transform is
/// ignored.
struct SavedComparison: Codable, Equatable {
    var version: Int? = 1
    var otherID: UUID?
    /// Column-major 4×4, B into A.
    var transform: [Float]?
    var verdict: CompareVerdict?
    var method: AlignMethod?
    var within2: Float?
    var within5: Float?
    var rms: Float?
    /// Per ChangeClass: area of the second scan (m²).
    var areas: [Float]?
    var removedArea: Float?
    var date: Date?

    static func fileName(other: UUID) -> String { "compare-\(other.uuidString).json" }

    init(otherID: UUID, result: AlignmentResult, changes: ChangeMap?, date: Date = Date()) {
        self.otherID = otherID
        let m = result.transform
        let cols = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
        transform = cols.flatMap { [$0.x, $0.y, $0.z, $0.w] }
        verdict = result.verdict
        method = result.method
        within2 = result.fit.within2
        within5 = result.fit.within5
        rms = result.fit.rms
        areas = changes?.areas
        removedArea = changes?.removedArea
        self.date = date
    }

    /// The transform, when there are 16 finite numbers forming a rigid motion (rotation within 1 % of orthonormal).
    var matrix: simd_float4x4? {
        guard let t = transform, t.count == 16, t.allSatisfy({ $0.isFinite }) else { return nil }
        let m = simd_float4x4(SIMD4<Float>(t[0], t[1], t[2], t[3]), SIMD4<Float>(t[4], t[5], t[6], t[7]),
                              SIMD4<Float>(t[8], t[9], t[10], t[11]), SIMD4<Float>(t[12], t[13], t[14], t[15]))
        let r = ScanCompare.rotationPart(m)
        let check: simd_float3x3 = r.transpose * r
        let id = matrix_identity_float3x3
        for c in 0..<3 {
            for k in 0..<3 where abs(check[c][k] - id[c][k]) > 0.01 { return nil }
        }
        guard abs(t[3]) < 1e-4, abs(t[7]) < 1e-4, abs(t[11]) < 1e-4, abs(t[15] - 1) < 1e-4 else { return nil }
        return m
    }

    static func load(_ url: URL) -> SavedComparison? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let saved = try? decoder.decode(SavedComparison.self, from: data), saved.matrix != nil else { return nil }
        return saved
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
