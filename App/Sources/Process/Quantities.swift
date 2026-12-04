import Foundation
import simd

// Floor area, wall area, ceiling height and volume of a scan (plan D2). Plain Foundation + simd, so it is tested
// on its own by Tests/Quantities/main.swift (compiled together with Models/PlanModel.swift).
//
// Room scans are worked out from the room plan (PlanModel: X right, Y forward, Z up, floor at Z = 0).
// Space scans are worked out from the triangle mesh (ARKit coordinates: metres, Y up) and are approximate.

/// Limits for the Space mesh rules, in one place.
enum QuantityLimits {
    /// A triangle is near-horizontal when its normal is within this angle of straight up or down.
    static let horizontalDegrees: Float = 25
    /// Height histogram bin size (metres).
    static let binSize: Float = 0.05
    /// A floor peak is "strong" when its bin holds at least this share of the largest bin.
    static let strongPeakShare: Float = 0.25
    /// Up-facing triangles within this distance of the floor height count as floor (metres).
    static let floorBand: Float = 0.15
    /// Volume is only computed when fewer than this share of edges are open (used by one triangle).
    static let maxBoundaryEdgeShare: Float = 0.02
    /// ... and fewer than this share of shared edges join triangles that face opposite ways.
    static let maxFlippedEdgeShare: Float = 0.02
    /// Vertices closer than this are treated as one when counting edges (metres).
    static let weldTolerance: Float = 0.001
    /// Wall ends closer than this are joined when a floor outline is built from the walls (metres).
    static let wallJoinTolerance: Float = 0.2
    /// Triangles with less area than this are ignored (m²).
    static let minTriangleArea: Float = 1e-10
}

// MARK: - Room scans

struct RoomQuantities: Equatable {
    struct Wall: Equatable {
        var id: UUID
        var label: String
        /// Centre-line length and height (metres).
        var length: Float
        var height: Float
        /// length × height (one face of the wall).
        var grossArea: Float
        /// Area of the doors, windows and openings cut into this wall (overlaps counted once).
        var openingArea: Float
        var openingCount: Int
        /// grossArea − openingArea.
        var netArea: Float
    }

    enum FloorSource: String, Equatable {
        case plan          // RoomPlan's floor outline(s)
        case walls         // derived: the wall centre lines form one closed loop
        case unavailable   // no outline and the walls do not close
    }

    var floorArea: Float?
    var floorSource: FloorSource
    /// Why the floor area is missing, or how it was derived.
    var floorNote: String?
    var walls: [Wall]
    var wallGrossArea: Float
    var wallOpeningArea: Float
    var wallNetArea: Float
    var ceilingHeight: Float?
    /// floorArea × ceilingHeight.
    var volume: Float?

    static func compute(_ plan: PlanModel) -> RoomQuantities {
        // Floor.
        var floorArea: Float?
        var source = FloorSource.unavailable
        var note: String?
        let usable = plan.floors.filter { $0.count >= 3 }
        if !usable.isEmpty {
            var sum: Float = 0
            for poly in usable { sum += abs(Geometry.polygonArea(poly)) }
            floorArea = sum
            source = .plan
        } else if let loop = Quantities.closedWallLoop(plan.walls) {
            floorArea = abs(Geometry.polygonArea(loop))
            source = .walls
            note = "From the wall centre lines (the room plan has no floor outline)"
        } else {
            note = plan.walls.isEmpty ? "The room plan has no floor or walls"
                : "The room plan has no floor outline and the walls do not form a closed loop"
        }

        // Walls.
        var walls: [Wall] = []
        var gross: Float = 0
        var openings: Float = 0
        for w in plan.walls {
            let length = max(0, w.size.x)
            let height = max(0, w.size.z)
            let g: Float = length * height
            let gaps = plan.gaps(in: w)
            var rects: [SIMD4<Float>] = []
            for gap in gaps {
                let r = SIMD4<Float>(gap.from, gap.bottom, gap.to, min(gap.top, height))
                rects.append(r)
            }
            let o = min(g, Quantities.unionArea(rects))
            let net = max(0, g - o)
            walls.append(Wall(id: w.id, label: w.label, length: length, height: height, grossArea: g,
                              openingArea: o, openingCount: gaps.count, netArea: net))
            gross += g
            openings += o
        }

        // Height and volume.
        let h = plan.ceilingHeight
        let ceiling: Float? = h > 0 ? h : nil
        var volume: Float?
        if let a = floorArea, let c = ceiling { volume = a * c }

        return RoomQuantities(floorArea: floorArea, floorSource: source, floorNote: note, walls: walls,
                              wallGrossArea: gross, wallOpeningArea: openings, wallNetArea: max(0, gross - openings),
                              ceilingHeight: ceiling, volume: volume)
    }
}

// MARK: - Space scans

struct SpaceQuantities: Equatable {
    /// Area of the up-facing near-horizontal triangles within `QuantityLimits.floorBand` of the floor height (m²).
    var floorArea: Float?
    /// Model Y of the floor.
    var floorHeight: Float?
    /// Dominant height of the down-facing near-horizontal triangles above the floor, minus the floor height.
    var ceilingHeight: Float?
    /// Enclosed volume by signed tetrahedra; only when the mesh is nearly closed (m³).
    var volume: Float?
    /// Why `volume` is nil.
    var volumeNote: String?
    /// floorArea × ceilingHeight when both exist: an estimate, not a measured volume (m³).
    var volumeEstimate: Float?
    /// Share of edges used by exactly one triangle (after joining vertices closer than 1 mm).
    var boundaryEdgeShare: Float?
    /// True when the mesh's normals were taken to point out of a closed solid (see `compute`).
    var flippedNormals = false

    /// The "openings" reason shown when the mesh is not closed enough.
    static let openingsNote = "the scan has openings"

    /// Works out the quantities of a mesh in ARKit coordinates (Y up).
    ///
    /// Which side is "inside": the app orients a Space mesh's faces toward the camera path, so a room scanned from
    /// inside has its floor facing up and its ceiling facing down. A closed mesh whose signed volume is positive has
    /// the other convention (faces pointing out of a solid, like a CAD box); its normals are then reversed for the
    /// up/down rules, so both give the same answer. An open mesh is taken as stored.
    static func compute(positions: [SIMD3<Float>], indices: [UInt32]) -> SpaceQuantities {
        var result = SpaceQuantities()
        let tris = Quantities.validTriangles(positions: positions, indices: indices)
        if tris.isEmpty {
            result.volumeNote = "the scan has no surface"
            return result
        }

        // Closedness and orientation.
        let edges = Quantities.edgeStats(positions: positions, indices: indices, triangles: tris)
        result.boundaryEdgeShare = edges.boundaryShare
        let closed = edges.boundaryShare < QuantityLimits.maxBoundaryEdgeShare
        let consistent = edges.flippedShare < QuantityLimits.maxFlippedEdgeShare
        var signedVolume: Double = 0
        if closed && consistent {
            signedVolume = Quantities.signedVolume(positions: positions, indices: indices, triangles: tris)
            result.volume = Float(abs(signedVolume))
        } else if !closed {
            result.volumeNote = openingsNote
        } else {
            result.volumeNote = "the surface's faces point different ways"
        }
        let sign: Float = signedVolume > 0 ? -1 : 1
        result.flippedNormals = signedVolume > 0

        // Near-horizontal faces, split into facing up (into the room from below) and facing down.
        let cosLimit: Float = cos(QuantityLimits.horizontalDegrees * Float.pi / 180)
        var upH: [Float] = [], upA: [Float] = []
        var downH: [Float] = [], downA: [Float] = []
        for t in tris {
            let a = positions[Int(indices[3 * t])]
            let b = positions[Int(indices[3 * t + 1])]
            let c = positions[Int(indices[3 * t + 2])]
            let cr: SIMD3<Float> = simd_cross(b - a, c - a)
            let len = simd_length(cr)
            let area: Float = len / 2
            let ny: Float = sign * cr.y / len
            let centre: SIMD3<Float> = (a + b + c) / 3
            if ny >= cosLimit {
                upH.append(centre.y); upA.append(area)
            } else if ny <= -cosLimit {
                downH.append(centre.y); downA.append(area)
            }
        }

        guard let floorY = Quantities.lowestStrongPeak(heights: upH, areas: upA) else { return result }
        result.floorHeight = floorY
        var floorArea: Float = 0
        for i in 0..<upH.count where abs(upH[i] - floorY) <= QuantityLimits.floorBand {
            floorArea += upA[i]
        }
        result.floorArea = floorArea

        // Ceiling: the strongest peak of down-facing faces clearly above the floor band.
        var ceilH: [Float] = [], ceilA: [Float] = []
        for i in 0..<downH.count where downH[i] > floorY + QuantityLimits.floorBand {
            ceilH.append(downH[i]); ceilA.append(downA[i])
        }
        if let ceilingY = Quantities.strongestPeak(heights: ceilH, areas: ceilA) {
            result.ceilingHeight = ceilingY - floorY
            result.volumeEstimate = floorArea * (ceilingY - floorY)
        }
        return result
    }
}

// MARK: - Shared helpers

enum Quantities {
    /// Indices of triangles with valid indices, finite corners and non-zero area.
    static func validTriangles(positions: [SIMD3<Float>], indices: [UInt32]) -> [Int] {
        let n = positions.count
        var out: [Int] = []
        out.reserveCapacity(indices.count / 3)
        for t in 0..<(indices.count / 3) {
            let ia = Int(indices[3 * t]), ib = Int(indices[3 * t + 1]), ic = Int(indices[3 * t + 2])
            if ia >= n || ib >= n || ic >= n { continue }
            let a = positions[ia], b = positions[ib], c = positions[ic]
            let cr: SIMD3<Float> = simd_cross(b - a, c - a)
            let area: Float = simd_length(cr) / 2
            if !area.isFinite || area < QuantityLimits.minTriangleArea { continue }
            out.append(t)
        }
        return out
    }

    struct EdgeStats { var boundaryShare: Float; var flippedShare: Float }

    /// Open-edge share and wrongly-oriented-edge share. Vertices closer than `weldTolerance` count as one vertex,
    /// so flat-shaded meshes (corners repeated per face) and meshes split into patches still join up.
    static func edgeStats(positions: [SIMD3<Float>], indices: [UInt32], triangles: [Int]) -> EdgeStats {
        // Weld by position.
        struct Key: Hashable { var x: Int32; var y: Int32; var z: Int32 }
        var map: [Key: UInt32] = [:]
        map.reserveCapacity(positions.count)
        var remap = [UInt32](repeating: 0, count: positions.count)
        let inv: Float = 1 / QuantityLimits.weldTolerance
        for (i, p) in positions.enumerated() {
            let q: SIMD3<Float> = (p * inv).rounded(.toNearestOrAwayFromZero)
            let lim: Float = 2_000_000_000
            let cx = Int32(max(-lim, min(lim, q.x.isFinite ? q.x : 0)))
            let cy = Int32(max(-lim, min(lim, q.y.isFinite ? q.y : 0)))
            let cz = Int32(max(-lim, min(lim, q.z.isFinite ? q.z : 0)))
            let k = Key(x: cx, y: cy, z: cz)
            if let j = map[k] { remap[i] = j; continue }
            let j = UInt32(map.count)
            map[k] = j
            remap[i] = j
        }
        // Edge keys: lower vertex << 32 | higher vertex << 1 | direction bit (needs fewer than 2^31 vertices).
        var keys: [UInt64] = []
        keys.reserveCapacity(triangles.count * 3)
        for t in triangles {
            for k in 0..<3 {
                let a = remap[Int(indices[3 * t + k])]
                let b = remap[Int(indices[3 * t + (k + 1) % 3])]
                if a == b { continue }
                let lo = min(a, b), hi = max(a, b)
                let dir: UInt64 = a < b ? 0 : 1
                let high: UInt64 = UInt64(lo) << 32
                let low: UInt64 = (UInt64(hi) << 1) & 0xFFFF_FFFF
                keys.append(high | low | dir)
            }
        }
        keys.sort()
        var unique = 0, boundary = 0, shared2 = 0, flipped = 0
        var e = 0
        while e < keys.count {
            let edge = keys[e] >> 1
            var f = e + 1
            while f < keys.count && keys[f] >> 1 == edge { f += 1 }
            unique += 1
            let count = f - e
            if count == 1 { boundary += 1 }
            if count == 2 {
                shared2 += 1
                // Two neighbours that agree on orientation walk the edge in opposite directions.
                if keys[e] & 1 == keys[e + 1] & 1 { flipped += 1 }
            }
            e = f
        }
        let b: Float = unique > 0 ? Float(boundary) / Float(unique) : 1
        let fl: Float = shared2 > 0 ? Float(flipped) / Float(shared2) : 0
        return EdgeStats(boundaryShare: b, flippedShare: fl)
    }

    /// Sum of signed tetrahedra (origin at the bounding-box centre for precision). Positive when the faces point
    /// out of the enclosed space (counter-clockwise seen from outside).
    static func signedVolume(positions: [SIMD3<Float>], indices: [UInt32], triangles: [Int]) -> Double {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = -lo
        for t in triangles {
            for k in 0..<3 {
                let p = positions[Int(indices[3 * t + k])]
                lo = simd_min(lo, p); hi = simd_max(hi, p)
            }
        }
        let o: SIMD3<Float> = (lo + hi) / 2
        var sum: Double = 0
        for t in triangles {
            let a = SIMD3<Double>(positions[Int(indices[3 * t])] - o)
            let b = SIMD3<Double>(positions[Int(indices[3 * t + 1])] - o)
            let c = SIMD3<Double>(positions[Int(indices[3 * t + 2])] - o)
            let v: Double = simd_dot(a, simd_cross(b, c))
            sum += v
        }
        return sum / 6
    }

    /// Area-weighted height histogram (bins of `QuantityLimits.binSize`) starting at the lowest height.
    private static func histogram(heights: [Float], areas: [Float]) -> (bins: [Float], base: Float)? {
        guard !heights.isEmpty, heights.count == areas.count else { return nil }
        var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
        for h in heights { lo = min(lo, h); hi = max(hi, h) }
        let size = QuantityLimits.binSize
        // Clamped as Float before converting, so a stray far-away triangle cannot overflow Int.
        let span: Float = min((hi - lo) / size, 1_000_000)
        guard span.isFinite else { return nil }
        var bins = [Float](repeating: 0, count: Int(span) + 1)
        let last = Float(bins.count - 1)
        for i in 0..<heights.count {
            let raw: Float = (heights[i] - lo) / size
            let b = Int(max(0, min(last, raw)))
            bins[b] += areas[i]
        }
        return (bins, lo)
    }

    /// Area-weighted mean height of the faces in bins `b - 1 ... b + 1`: the peak's height, finer than a bin.
    private static func refine(_ b: Int, base: Float, heights: [Float], areas: [Float]) -> Float {
        let size = QuantityLimits.binSize
        let from: Float = base + Float(b - 1) * size
        let to: Float = base + Float(b + 2) * size
        var sum: Float = 0, weight: Float = 0
        for i in 0..<heights.count where heights[i] >= from && heights[i] < to {
            sum += heights[i] * areas[i]
            weight += areas[i]
        }
        let centre: Float = base + (Float(b) + 0.5) * size
        return weight > 0 ? sum / weight : centre
    }

    /// The lowest bin holding at least `strongPeakShare` of the largest bin, moved up to its local maximum, then
    /// refined to the weighted mean height around it. Nil when there is nothing.
    static func lowestStrongPeak(heights: [Float], areas: [Float]) -> Float? {
        guard let hist = histogram(heights: heights, areas: areas) else { return nil }
        let bins = hist.bins, base = hist.base
        let top = bins.max() ?? 0
        guard top > 0 else { return nil }
        let threshold: Float = top * QuantityLimits.strongPeakShare
        guard var b = bins.firstIndex(where: { $0 >= threshold }) else { return nil }
        while b + 1 < bins.count && bins[b + 1] > bins[b] { b += 1 }
        return refine(b, base: base, heights: heights, areas: areas)
    }

    /// The largest bin, refined. Nil when there is nothing.
    static func strongestPeak(heights: [Float], areas: [Float]) -> Float? {
        guard let hist = histogram(heights: heights, areas: areas) else { return nil }
        let bins = hist.bins, base = hist.base
        var best = 0
        for i in 0..<bins.count where bins[i] > bins[best] { best = i }
        guard bins[best] > 0 else { return nil }
        return refine(best, base: base, heights: heights, areas: areas)
    }

    /// Area of the union of axis-aligned rectangles given as (minX, minY, maxX, maxY); empty ones are skipped.
    static func unionArea(_ rects: [SIMD4<Float>]) -> Float {
        let r = rects.filter { $0.z > $0.x && $0.w > $0.y }
        guard !r.isEmpty else { return 0 }
        var xs: [Float] = []
        for q in r { xs.append(q.x); xs.append(q.z) }
        xs = Array(Set(xs)).sorted()
        var area: Float = 0
        for i in 0..<(xs.count - 1) {
            let x0 = xs[i], x1 = xs[i + 1]
            let mid: Float = (x0 + x1) / 2
            var spans: [(Float, Float)] = []
            for q in r where q.x <= mid && q.z >= mid { spans.append((q.y, q.w)) }
            if spans.isEmpty { continue }
            spans.sort { $0.0 < $1.0 }
            var covered: Float = 0
            var curLo = spans[0].0, curHi = spans[0].1
            for s in spans.dropFirst() {
                if s.0 > curHi {
                    covered += curHi - curLo
                    curLo = s.0; curHi = s.1
                } else {
                    curHi = max(curHi, s.1)
                }
            }
            covered += curHi - curLo
            area += covered * (x1 - x0)
        }
        return area
    }

    /// When the walls' centre lines form exactly one closed loop (every joined wall end meets exactly two walls,
    /// all connected), the loop's corner points in order. Otherwise nil: no outline is guessed.
    static func closedWallLoop(_ walls: [PlanElement]) -> [SIMD2<Float>]? {
        guard walls.count >= 3 else { return nil }
        let tol = QuantityLimits.wallJoinTolerance
        // Join wall ends into corners.
        var corners: [SIMD2<Float>] = []
        var counts: [Float] = []
        func corner(_ p: SIMD2<Float>) -> Int {
            for i in 0..<corners.count {
                let c: SIMD2<Float> = corners[i] / counts[i]
                if simd_distance(c, p) <= tol {
                    corners[i] += p; counts[i] += 1
                    return i
                }
            }
            corners.append(p); counts.append(1)
            return corners.count - 1
        }
        var ends: [(Int, Int)] = []
        for w in walls {
            let a = corner(w.start), b = corner(w.end)
            if a == b { return nil }          // a wall shorter than the join distance
            ends.append((a, b))
        }
        // Every corner joins exactly two walls.
        var degree = [Int](repeating: 0, count: corners.count)
        for (a, b) in ends { degree[a] += 1; degree[b] += 1 }
        if degree.contains(where: { $0 != 2 }) { return nil }
        // Walk the loop; it must use every wall.
        var used = [Bool](repeating: false, count: ends.count)
        var order: [Int] = [ends[0].0]
        var current = ends[0].1
        used[0] = true
        while current != order[0] {
            order.append(current)
            guard let next = ends.indices.first(where: { !used[$0] && (ends[$0].0 == current || ends[$0].1 == current) }) else {
                return nil
            }
            used[next] = true
            current = ends[next].0 == current ? ends[next].1 : ends[next].0
        }
        if used.contains(false) { return nil }   // more than one loop
        return order.map { corners[$0] / counts[$0] }
    }
}
