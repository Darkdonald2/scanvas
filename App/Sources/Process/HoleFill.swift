import Foundation
import simd

/// Limits for filling small holes (plan A5). Metres.
enum HoleFillLimits {
    /// A hole's rim may have at most this many edges.
    static let maxEdges = 40
    /// The largest distance between any two rim vertices.
    static let maxDiameter: Float = 0.25
    /// Every rim vertex must lie within this distance of the rim's best-fit plane.
    static let maxPlaneDistance: Float = 0.02
    /// The fill's normal and the average normal of the triangles around the rim must agree at least this well
    /// (cosine of the angle between them: 0.5 is 60°). An open surface's own outer border points the other way.
    static let minNormalAgreement: Float = 0.5
    /// A new triangle smaller than this (square metres) counts as zero area: the hole is left as it is.
    static let minTriangleArea: Float = 1e-7
}

/// Fills small, flat holes in a scanned mesh (plan A5). Foundation + simd only, tested by Tests/HoleFill.
///
/// A hole is a closed loop of boundary edges (edges used by exactly one triangle). A loop is filled only if all of
/// these hold, otherwise it is left exactly as it was:
/// - every rim vertex has exactly one boundary edge in and one out, and touches no edge used by three or more
///   triangles or by two triangles wound the same way (no bow-ties, junctions or non-manifold edges);
/// - at most `maxEdges` edges, at most `maxDiameter` across, every vertex within `maxPlaneDistance` of the rim's
///   best-fit plane (Newell's normal through the rim's centroid);
/// - it is a hole and not the outer border of an open surface: (1) the fill's normal, taken from the fill's own
///   winding, agrees with the area-weighted average normal of the triangles on the rim, and (2) every one of those
///   triangles lies outside the filled polygon (its third vertex is on the far side of its rim edge, seen along the
///   fill normal). Around a hole the surface's triangles circle the gap one way; around a surface's outer border
///   they circle it the other way, so the fill would face backwards and its polygon would cover the surface itself:
///   both tests fail. A cylinder's open end fails (1) because the triangles there face sideways;
/// - every new triangle has an area of at least `minTriangleArea` and faces the same way as the fill (so the fan
///   from the centroid never folds over: the rim must be star-shaped around its centroid).
///
/// A triangular hole gets one triangle and no new vertex; any other hole gets a fan from one new vertex at the rim's
/// centroid. Each new triangle uses its rim edge in the opposite direction to the existing triangle there, so the
/// winding continues the surface's. New triangles are appended after the existing ones, new vertices after the
/// existing vertices; nothing existing is moved, removed or reordered, and a mesh with nothing to fill is returned
/// unchanged.
enum HoleFill {
    struct Report {
        /// Closed or broken chains of boundary edges found.
        var loopsFound = 0
        var holesFilled = 0
        var trianglesAdded = 0
        var verticesAdded = 0
        /// Loops left, by the first reason found.
        var tooLong = 0
        var tooLarge = 0
        var notFlat = 0
        var notHole = 0
        var junction = 0
        var degenerate = 0
        /// The new triangles (triangle numbers, i.e. index / 3): always the end of the triangle list.
        var filledTriangles: Range<Int> = 0..<0

        var summary: String {
            var s = "hole fill: \(holesFilled) of \(loopsFound) boundary loops filled"
            s += ", \(trianglesAdded) triangles and \(verticesAdded) vertices added"
            s += "; left: \(tooLong) too long, \(tooLarge) too large, \(notFlat) not flat"
            s += ", \(notHole) open borders, \(junction) at junctions, \(degenerate) degenerate"
            return s
        }
    }

    /// A boundary edge as its triangle uses it: `from` → `to`, with the triangle and its third vertex.
    private struct Edge {
        var from: UInt32
        var to: UInt32
        var triangle: Int32
        var opposite: UInt32
    }

    private enum Verdict { case fill, tooLong, tooLarge, notFlat, notHole, degenerate }

    /// Fills the small holes in place. `normals`, `colors` and `faceClasses` are extended for the new vertices and
    /// triangles only when they match the mesh (one per vertex, one per vertex, one per triangle); otherwise they are
    /// left alone. New vertex: normal = the fill plane's normal turned to agree with the rim vertices' normals, colour
    /// = the average of the rim colours. New triangles take the most common class of the triangles on the rim.
    static func fill(positions: inout [SIMD3<Float>], normals: inout [SIMD3<Float>], colors: inout [SIMD3<UInt8>],
                     indices: inout [UInt32], faceClasses: inout [UInt8]) -> Report {
        var report = Report()
        let vertexCount = positions.count
        let triCount = indices.count / 3
        report.filledTriangles = triCount..<triCount
        guard triCount > 0, indices.count == triCount * 3 else { return report }
        // Sort keys below pack two vertex numbers into 63 bits.
        guard vertexCount > 0, vertexCount < (1 << 31) else { return report }
        for i in indices where Int(i) >= vertexCount { return report }

        var bad = [Bool](repeating: false, count: vertexCount)
        let edges = boundaryEdges(positions: positions, indices: indices, bad: &bad)
        guard !edges.isEmpty else { return report }

        // Each rim vertex must have exactly one boundary edge leaving it and one arriving.
        var outEdge = [Int32](repeating: -1, count: vertexCount)
        var outCount = [UInt8](repeating: 0, count: vertexCount)
        var inCount = [UInt8](repeating: 0, count: vertexCount)
        for (e, edge) in edges.enumerated() {
            let a = Int(edge.from), b = Int(edge.to)
            if outCount[a] < 255 { outCount[a] += 1 }
            if inCount[b] < 255 { inCount[b] += 1 }
            outEdge[a] = Int32(e)
        }
        for v in 0..<vertexCount where outCount[v] > 1 || inCount[v] > 1 || outCount[v] != inCount[v] {
            bad[v] = true
        }

        let keepNormals = normals.count == vertexCount
        let keepColors = colors.count == vertexCount
        let keepClasses = faceClasses.count == triCount
        var newPositions: [SIMD3<Float>] = []
        var newNormals: [SIMD3<Float>] = []
        var newColors: [SIMD3<UInt8>] = []
        var newIndices: [UInt32] = []
        var newClasses: [UInt8] = []

        var visited = [Bool](repeating: false, count: edges.count)
        var loop: [Int] = []
        for start in 0..<edges.count where !visited[start] {
            // Walk the chain from this edge until it closes, breaks, or reaches a junction.
            loop.removeAll(keepingCapacity: true)
            var e = start
            var closed = false
            var clean = !bad[Int(edges[start].from)]
            while true {
                visited[e] = true
                loop.append(e)
                let v = Int(edges[e].to)
                if bad[v] { clean = false; break }
                let next = Int(outEdge[v])
                if next < 0 { clean = false; break }
                if next == start { closed = true; break }
                if visited[next] { clean = false; break }
                e = next
            }
            report.loopsFound += 1
            guard closed && clean && loop.count >= 3 else {
                report.junction += 1
                continue
            }
            let rim: [Edge] = loop.map { edges[$0] }
            var centroid = SIMD3<Float>.zero
            var planeNormal = SIMD3<Float>.zero
            let verdict = judge(rim, positions: positions, indices: indices, centroid: &centroid, normal: &planeNormal)
            switch verdict {
            case .tooLong: report.tooLong += 1; continue
            case .tooLarge: report.tooLarge += 1; continue
            case .notFlat: report.notFlat += 1; continue
            case .notHole: report.notHole += 1; continue
            case .degenerate: report.degenerate += 1; continue
            case .fill: break
            }

            // The class the new triangles take: the most common one on the rim.
            var cls: UInt8 = 0
            if keepClasses {
                var counts: [UInt8: Int] = [:]
                for edge in rim { counts[faceClasses[Int(edge.triangle)], default: 0] += 1 }
                var bestCount = -1
                for (key, count) in counts where count > bestCount || (count == bestCount && key < cls) {
                    cls = key
                    bestCount = count
                }
            }
            if rim.count == 3 {
                // Edges a→b, b→c, c→a become a→c, c→b, b→a: the triangle (a, c, b).
                let a = rim[0].from, b = rim[1].from, c = rim[2].from
                newIndices += [a, c, b]
                if keepClasses { newClasses.append(cls) }
                report.trianglesAdded += 1
            } else {
                let centre = UInt32(vertexCount + newPositions.count)
                newPositions.append(centroid)
                if keepNormals {
                    var around = SIMD3<Float>.zero
                    for edge in rim { around += normals[Int(edge.from)] }
                    let n: SIMD3<Float> = simd_dot(around, planeNormal) < 0 ? -planeNormal : planeNormal
                    newNormals.append(n)
                }
                if keepColors {
                    var sum = SIMD3<Float>.zero
                    for edge in rim { sum += SIMD3<Float>(colors[Int(edge.from)]) }
                    let mean: SIMD3<Float> = sum / Float(rim.count)
                    let r = UInt8(max(0, min(255, mean.x.rounded())))
                    let g = UInt8(max(0, min(255, mean.y.rounded())))
                    let b = UInt8(max(0, min(255, mean.z.rounded())))
                    newColors.append(SIMD3<UInt8>(r, g, b))
                }
                for edge in rim {
                    // The rim edge from → to is used here as to → from.
                    newIndices += [edge.to, edge.from, centre]
                    if keepClasses { newClasses.append(cls) }
                }
                report.trianglesAdded += rim.count
                report.verticesAdded += 1
            }
            report.holesFilled += 1
        }

        guard report.holesFilled > 0 else { return report }
        positions += newPositions
        if keepNormals { normals += newNormals }
        if keepColors { colors += newColors }
        indices += newIndices
        if keepClasses { faceClasses += newClasses }
        report.filledTriangles = triCount..<(triCount + report.trianglesAdded)
        return report
    }

    // MARK: Boundary

    /// Every edge used by exactly one triangle, in that triangle's direction. Marks as `bad` the vertices of edges
    /// used by three or more triangles, of edges two triangles use in the same direction, and of triangles that
    /// repeat a vertex. Edges are found from one sorted array of keys (8 bytes per triangle corner), not a dictionary.
    private static func boundaryEdges(positions: [SIMD3<Float>], indices: [UInt32], bad: inout [Bool]) -> [Edge] {
        let triCount = indices.count / 3
        // Key: smaller vertex << 33 | larger vertex << 1 | 1 if the edge runs from the smaller vertex.
        var keys = [UInt64]()
        keys.reserveCapacity(indices.count)
        for t in 0..<triCount {
            let i0 = indices[3 * t], i1 = indices[3 * t + 1], i2 = indices[3 * t + 2]
            if i0 == i1 || i1 == i2 || i0 == i2 {
                bad[Int(i0)] = true; bad[Int(i1)] = true; bad[Int(i2)] = true
                continue
            }
            keys.append(edgeKey(i0, i1))
            keys.append(edgeKey(i1, i2))
            keys.append(edgeKey(i2, i0))
        }
        keys.sort()
        var single: [UInt64] = []   // undirected keys (without the direction bit) used once
        var i = 0
        while i < keys.count {
            let pair = keys[i] >> 1
            var j = i + 1
            while j < keys.count && keys[j] >> 1 == pair { j += 1 }
            let uses = j - i
            if uses == 1 {
                single.append(pair)
            } else if uses > 2 || keys[i] == keys[i + 1] {
                let lo = Int(pair >> 32), hi = Int(pair & 0xFFFF_FFFF)
                bad[lo] = true
                bad[hi] = true
            }
            i = j
        }
        keys = []
        guard !single.isEmpty else { return [] }
        var edges: [Edge] = []
        edges.reserveCapacity(single.count)
        for t in 0..<triCount {
            for k in 0..<3 {
                let a = indices[3 * t + k]
                let b = indices[3 * t + (k + 1) % 3]
                let c = indices[3 * t + (k + 2) % 3]
                if a == b || b == c || a == c { continue }
                let pair = edgeKey(a, b) >> 1
                if contains(single, pair) {
                    edges.append(Edge(from: a, to: b, triangle: Int32(t), opposite: c))
                }
            }
        }
        return edges
    }

    private static func edgeKey(_ a: UInt32, _ b: UInt32) -> UInt64 {
        let lo = UInt64(min(a, b)), hi = UInt64(max(a, b))
        let forward: UInt64 = a < b ? 1 : 0
        return (lo << 33) | (hi << 1) | forward
    }

    /// Binary search in a sorted array.
    private static func contains(_ sorted: [UInt64], _ value: UInt64) -> Bool {
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid] < value { lo = mid + 1 } else { hi = mid }
        }
        return lo < sorted.count && sorted[lo] == value
    }

    // MARK: One loop

    /// Decides whether one closed rim (edges in the existing triangles' direction) is a small flat hole that can be
    /// filled safely. Sets the rim's centroid and the fill's unit normal (facing the way the new triangles face).
    private static func judge(_ rim: [Edge], positions: [SIMD3<Float>], indices: [UInt32],
                              centroid: inout SIMD3<Float>, normal: inout SIMD3<Float>) -> Verdict {
        let n = rim.count
        guard n <= HoleFillLimits.maxEdges else { return .tooLong }
        var points: [SIMD3<Float>] = []
        points.reserveCapacity(n)
        for edge in rim { points.append(positions[Int(edge.from)]) }

        // Size: the largest distance between two rim vertices.
        let limit2: Float = HoleFillLimits.maxDiameter * HoleFillLimits.maxDiameter
        for i in 0..<n {
            for j in (i + 1)..<n where simd_distance_squared(points[i], points[j]) > limit2 {
                return .tooLarge
            }
        }

        // Plane: Newell's normal through the centroid, taken in the fill's order (the rim reversed), so it faces
        // the way the new triangles will.
        var c = SIMD3<Float>.zero
        for p in points { c += p }
        c /= Float(n)
        var newell = SIMD3<Float>.zero
        for i in 0..<n {
            let p: SIMD3<Float> = points[i] - c
            let q: SIMD3<Float> = points[(i + 1) % n] - c
            newell += simd_cross(p, q)
        }
        newell = -newell                      // the fill runs the rim backwards
        let length = simd_length(newell)
        guard length > 1e-9 else { return .degenerate }
        let unit: SIMD3<Float> = newell / length
        for p in points {
            let d: Float = abs(simd_dot(p - c, unit))
            if d > HoleFillLimits.maxPlaneDistance { return .notFlat }
        }

        // Hole, not outer border (1): the triangles on the rim face the way the fill does.
        var around = SIMD3<Float>.zero
        for edge in rim {
            let t = Int(edge.triangle)
            let a = positions[Int(indices[3 * t])]
            let b = positions[Int(indices[3 * t + 1])]
            let d = positions[Int(indices[3 * t + 2])]
            around += simd_cross(b - a, d - a)
        }
        let aroundLength = simd_length(around)
        guard aroundLength > 1e-12 else { return .notHole }
        let agreement: Float = simd_dot(unit, around / aroundLength)
        guard agreement >= HoleFillLimits.minNormalAgreement else { return .notHole }

        // Hole, not outer border (2): every rim triangle lies outside the filled polygon. Seen along the fill normal
        // the fill runs counter-clockwise, so its inside is to the left of each fill edge (to → from), i.e. towards
        // cross(unit, from − to); the rim triangle's third vertex must be on the other side.
        for edge in rim {
            let a = positions[Int(edge.from)]
            let b = positions[Int(edge.to)]
            let q = positions[Int(edge.opposite)]
            let inward: SIMD3<Float> = simd_cross(unit, a - b)
            let side: Float = simd_dot(q - a, inward)
            guard side < 0 else { return .notHole }
        }

        // New triangles: none may be (nearly) zero area or face against the fill.
        let minDouble: Float = 2 * HoleFillLimits.minTriangleArea
        if n == 3 {
            let a = points[0], b = points[1], d = points[2]
            let cross: SIMD3<Float> = simd_cross(d - a, b - a)          // triangle (a, c, b)
            guard simd_length(cross) >= minDouble, simd_dot(cross, unit) > 0 else { return .degenerate }
        } else {
            for i in 0..<n {
                let from = points[i]
                let to = points[(i + 1) % n]
                let cross: SIMD3<Float> = simd_cross(from - to, c - to)  // triangle (to, from, centre)
                guard simd_length(cross) >= minDouble, simd_dot(cross, unit) > 0 else { return .degenerate }
            }
        }
        centroid = c
        normal = unit
        return .fill
    }
}
