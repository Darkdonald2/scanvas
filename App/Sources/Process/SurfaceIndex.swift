import Foundation
import simd

// Shared pieces of the point-to-plane ICP used by CameraRefiner (photos onto the mesh) and ScanCompare (one scan
// onto another, plan F3): a voxel grid for nearest-neighbour lookups, the mesh's triangle centres and normals
// searchable at three scales, and the small dense solver. Plain Foundation + simd, so ScanCompare's command-line
// test (Tests/ScanCompare/main.swift) compiles it too.
//
// These were moved here unchanged from CameraRefiner.swift: the same cells, the same lookups and the same
// elimination order, so the refiner's results (validated on a real scan) are exactly what they were.

/// Points (by index into an array the caller keeps) bucketed into cubic cells.
struct SpatialGrid {
    let cell: Float
    var cells: [Int64: [Int32]] = [:]

    init(cell: Float) { self.cell = cell }

    static func key(_ x: Int, _ y: Int, _ z: Int) -> Int64 {
        (Int64(x) & 0x1FFFFF) << 42 | (Int64(y) & 0x1FFFFF) << 21 | (Int64(z) & 0x1FFFFF)
    }

    func key(_ p: SIMD3<Float>) -> Int64 {
        Self.key(Int(floor(p.x / cell)), Int(floor(p.y / cell)), Int(floor(p.z / cell)))
    }

    mutating func insert(_ index: Int32, _ p: SIMD3<Float>) {
        cells[key(p), default: []].append(index)
    }

    /// Nearest point within `maxDist` (which must not be larger than the cell).
    func nearest(_ p: SIMD3<Float>, maxDist: Float, in centres: [SIMD3<Float>]) -> Int? {
        let cx = Int(floor(p.x / cell)), cy = Int(floor(p.y / cell)), cz = Int(floor(p.z / cell))
        var best = -1
        var bestD = maxDist * maxDist
        for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
            guard let list = cells[Self.key(cx + dx, cy + dy, cz + dz)] else { continue }
            for i in list {
                let d = simd_distance_squared(centres[Int(i)], p)
                if d < bestD { bestD = d; best = Int(i) }
            }
        } } }
        return best >= 0 ? best : nil
    }
}

/// A mesh's triangle centres and unit normals, searchable at three scales:
/// `fine` (every centre, matches up to 6 cm), `medium` (one centre per 3 cm cube, up to 12 cm) and
/// `coarse` (one centre per 12 cm cube, up to 50 cm).
struct SurfaceTarget {
    var centres: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    /// Only filled when asked for (`keepRadii`): each kept triangle's largest centre-to-corner distance, scaled up
    /// by √step when triangles were skipped, so a centre stands for the patch of surface around it.
    var radii: [Float] = []
    /// Every `step`-th triangle was kept (1 = all).
    var step = 1
    var fine = SpatialGrid(cell: 0.06)        // every point: matches up to 6 cm
    var medium = SpatialGrid(cell: 0.12)      // one point per 3 cm: matches up to 12 cm
    var coarse = SpatialGrid(cell: 0.5)       // one point per 12 cm: matches up to 50 cm
    /// Indices (into `centres`) of the points in `medium`, in insertion order.
    var mediumIndices: [Int32] = []

    init() {}

    /// `maxTriangles`: above this, every n-th triangle is used (CameraRefiner: 1.5 million).
    init(positions: [SIMD3<Float>], indices: [UInt32], maxTriangles: Int = 1_500_000, keepRadii: Bool = false) {
        let tris = indices.count / 3
        let step = max(1, tris / maxTriangles)
        self.step = step
        centres.reserveCapacity(tris / step)
        normals.reserveCapacity(tris / step)
        let radiusScale: Float = Float(step).squareRoot()
        var seenMedium = Set<Int64>(), seenCoarse = Set<Int64>()
        for t in stride(from: 0, to: tris, by: step) {
            let a = positions[Int(indices[3 * t])], b = positions[Int(indices[3 * t + 1])], c = positions[Int(indices[3 * t + 2])]
            let n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            guard len > 1e-8 else { continue }
            let centre = (a + b + c) / 3
            let index = Int32(centres.count)
            centres.append(centre)
            normals.append(n / len)
            if keepRadii {
                let r: Float = max(simd_distance(a, centre), simd_distance(b, centre), simd_distance(c, centre))
                radii.append(r * radiusScale)
            }
            fine.insert(index, centre)
            if seenMedium.insert(SpatialGrid.key(Int(floor(centre.x / 0.03)), Int(floor(centre.y / 0.03)), Int(floor(centre.z / 0.03)))).inserted {
                medium.insert(index, centre)
                mediumIndices.append(index)
            }
            if seenCoarse.insert(SpatialGrid.key(Int(floor(centre.x / 0.12)), Int(floor(centre.y / 0.12)), Int(floor(centre.z / 0.12)))).inserted {
                coarse.insert(index, centre)
            }
        }
    }

    var isEmpty: Bool { centres.isEmpty }

    func grid(for maxDist: Float) -> SpatialGrid {
        maxDist <= 0.06 ? fine : (maxDist <= 0.12 ? medium : coarse)
    }
}

/// Small helpers shared by the ICP code.
enum ICPMath {
    static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        return s[s.count / 2]
    }

    static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(t, 1)
        return m
    }

    /// Solves the 6×6 system with Gaussian elimination and partial pivoting.
    static func solve6(_ a: [Double], _ b: [Double]) -> [Double]? {
        solve(a, b, n: 6)
    }

    /// Solves the n×n system (row-major `a`) with Gaussian elimination and partial pivoting; nil when singular.
    /// For n = 6 this is, operation for operation, the solver CameraRefiner always used.
    static func solve(_ a: [Double], _ b: [Double], n: Int) -> [Double]? {
        guard n > 0, a.count == n * n, b.count == n else { return nil }
        var m = a, r = b
        for col in 0..<n {
            var piv = col
            if col + 1 < n {
                for row in (col + 1)..<n where abs(m[row * n + col]) > abs(m[piv * n + col]) { piv = row }
            }
            guard abs(m[piv * n + col]) > 1e-12 else { return nil }
            if piv != col {
                for k in 0..<n { m.swapAt(col * n + k, piv * n + k) }
                r.swapAt(col, piv)
            }
            if col + 1 < n {
                for row in (col + 1)..<n {
                    let f = m[row * n + col] / m[col * n + col]
                    guard f != 0 else { continue }
                    for k in col..<n { m[row * n + k] -= f * m[col * n + k] }
                    r[row] -= f * r[col]
                }
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var s = r[row]
            if row + 1 < n {
                for k in (row + 1)..<n { s -= m[row * n + k] * x[k] }
            }
            x[row] = s / m[row * n + row]
        }
        return x
    }
}
