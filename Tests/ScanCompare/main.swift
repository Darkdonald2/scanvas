// Checks the scan comparison (plan F3, App/Sources/Process/ScanCompare.swift) and the grid/ICP pieces shared with
// the camera refiner (App/Sources/Process/SurfaceIndex.swift). Built and run by CI:
//   swiftc -O -wmo App/Sources/Models/PlanModel.swift App/Sources/Process/Quantities.swift \
//     App/Sources/Process/SurfaceIndex.swift App/Sources/Process/ScanCompare.swift Tests/ScanCompare/main.swift \
//     -o scan-compare-test && ./scan-compare-test
//
// Rooms are built in a room frame (floor at Y = 0, X 0…W, Z 0…D) and placed in each scan's ARKit world by a known
// turn about Y and shift, so the true transform from the second scan to the first is known. The two scans are
// tessellated differently (4.5 cm and 5 cm grids) and every vertex gets 5 mm (standard deviation) of noise.

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}
func f(_ v: Float, _ digits: Int = 3) -> String { String(format: "%.\(digits)f", Double(v)) }
func deg(_ r: Float) -> Float { r * 180 / Float.pi }
func rad(_ d: Float) -> Float { d * Float.pi / 180 }

// MARK: Random numbers (seeded, so every run is the same)

struct Rng {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func gauss() -> Float {
        let u1 = max(1e-7, uniform()), u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * Float.pi * u2)
    }
}

// MARK: Synthetic rooms

struct Mesh {
    var positions: [SIMD3<Float>] = []
    var indices: [UInt32] = []
    /// Per vertex: position in the room frame (before placing and noise), and a tag (0 room, 1 east wall, 2 extra box).
    var room: [SIMD3<Float>] = []
    var tags: [UInt8] = []
    var triangleCount: Int { indices.count / 3 }
}

struct RoomSpec {
    var w: Float = 6
    var d: Float = 4.5
    var h: Float = 2.6
    var door = true
    var table = true
    var cupboard = true
    /// Moves the east wall (X = w) outward by this much; floor, ceiling and side walls follow it.
    var eastShift: Float = 0
    /// A box standing on the floor (no bottom face): min and max corner in the room frame.
    var extraBox: (SIMD3<Float>, SIMD3<Float>)? = nil
    /// Keep only triangles whose room-frame centre passes (a partial scan).
    var keep: ((SIMD3<Float>) -> Bool)? = nil
}

struct Builder {
    var mesh = Mesh()
    let spacing: Float
    let keep: ((SIMD3<Float>) -> Bool)?

    /// Rectangle o + s·u + t·v (s, t in 0…1) as a grid of triangles about `spacing` apart, facing along `facing`.
    mutating func rect(_ o: SIMD3<Float>, _ u: SIMD3<Float>, _ v: SIMD3<Float>, facing: SIMD3<Float>, tag: UInt8 = 0) {
        let nu = max(1, Int((simd_length(u) / spacing).rounded(.up)))
        let nv = max(1, Int((simd_length(v) / spacing).rounded(.up)))
        let base = UInt32(mesh.positions.count)
        for j in 0...nv {
            for i in 0...nu {
                let s = Float(i) / Float(nu), t = Float(j) / Float(nv)
                let p: SIMD3<Float> = o + u * s + v * t
                mesh.positions.append(p)
                mesh.room.append(p)
                mesh.tags.append(tag)
            }
        }
        let n: SIMD3<Float> = simd_cross(u, v)
        let flip = simd_dot(n, facing) < 0
        let row = UInt32(nu + 1)
        for j in 0..<nv {
            for i in 0..<nu {
                let a = base + UInt32(j) * row + UInt32(i)
                let b = a + 1, c = a + row + 1, e = a + row
                for tri in [[a, b, c], [a, c, e]] {
                    let centre: SIMD3<Float> = (mesh.room[Int(tri[0])] + mesh.room[Int(tri[1])] + mesh.room[Int(tri[2])]) / 3
                    if let keep, !keep(centre) { continue }
                    if flip { mesh.indices += [tri[0], tri[2], tri[1]] } else { mesh.indices += tri }
                }
            }
        }
    }

    /// A box with outward faces and no bottom. `skip`: "front" (z min), "back" (z max).
    mutating func box(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>, tag: UInt8 = 0, skip: Set<String> = []) {
        let size: SIMD3<Float> = hi - lo
        let ex = SIMD3<Float>(size.x, 0, 0), ey = SIMD3<Float>(0, size.y, 0), ez = SIMD3<Float>(0, 0, size.z)
        rect(SIMD3<Float>(lo.x, hi.y, lo.z), ex, ez, facing: SIMD3<Float>(0, 1, 0), tag: tag)
        rect(lo, ez, ey, facing: SIMD3<Float>(-1, 0, 0), tag: tag)
        rect(SIMD3<Float>(hi.x, lo.y, lo.z), ez, ey, facing: SIMD3<Float>(1, 0, 0), tag: tag)
        if !skip.contains("front") { rect(lo, ex, ey, facing: SIMD3<Float>(0, 0, -1), tag: tag) }
        if !skip.contains("back") { rect(SIMD3<Float>(lo.x, lo.y, hi.z), ex, ey, facing: SIMD3<Float>(0, 0, 1), tag: tag) }
    }
}

func buildRoom(_ spec: RoomSpec, spacing: Float) -> Mesh {
    var b = Builder(spacing: spacing, keep: spec.keep)
    let w = spec.w + spec.eastShift, d = spec.d, h = spec.h
    let up = SIMD3<Float>(0, h, 0)
    // Floor and ceiling.
    b.rect(SIMD3<Float>(0, 0, 0), SIMD3<Float>(w, 0, 0), SIMD3<Float>(0, 0, d), facing: SIMD3<Float>(0, 1, 0))
    b.rect(SIMD3<Float>(0, h, 0), SIMD3<Float>(w, 0, 0), SIMD3<Float>(0, 0, d), facing: SIMD3<Float>(0, -1, 0))
    // West, east (tag 1), north.
    b.rect(SIMD3<Float>(0, 0, 0), SIMD3<Float>(0, 0, d), up, facing: SIMD3<Float>(1, 0, 0))
    b.rect(SIMD3<Float>(w, 0, 0), SIMD3<Float>(0, 0, d), up, facing: SIMD3<Float>(-1, 0, 0), tag: 1)
    b.rect(SIMD3<Float>(0, 0, d), SIMD3<Float>(w, 0, 0), up, facing: SIMD3<Float>(0, 0, -1))
    // South wall, with a doorway 1.0…1.9 m along, 2.1 m high.
    if spec.door {
        b.rect(SIMD3<Float>(0, 0, 0), SIMD3<Float>(1.0, 0, 0), up, facing: SIMD3<Float>(0, 0, 1))
        b.rect(SIMD3<Float>(1.9, 0, 0), SIMD3<Float>(w - 1.9, 0, 0), up, facing: SIMD3<Float>(0, 0, 1))
        b.rect(SIMD3<Float>(1.0, 2.1, 0), SIMD3<Float>(0.9, 0, 0), SIMD3<Float>(0, h - 2.1, 0), facing: SIMD3<Float>(0, 0, 1))
    } else {
        b.rect(SIMD3<Float>(0, 0, 0), SIMD3<Float>(w, 0, 0), up, facing: SIMD3<Float>(0, 0, 1))
    }
    if spec.table { b.box(SIMD3<Float>(3.2, 0, 1.5), SIMD3<Float>(4.4, 0.75, 2.3)) }
    // A tall cupboard against the north wall near the west corner.
    if spec.cupboard { b.box(SIMD3<Float>(0.3, 0, d - 0.6), SIMD3<Float>(1.3, 2.0, d), skip: ["back"]) }
    if let extra = spec.extraBox { b.box(extra.0, extra.1, tag: 2) }
    return b.mesh
}

/// Places a room-frame mesh in a scan's world and adds noise.
func place(_ m: Mesh, _ pose: simd_float4x4, noise: Float, seed: UInt64) -> Mesh {
    var rng = Rng(state: seed)
    var out = m
    for i in out.positions.indices {
        let e = SIMD3<Float>(rng.gauss(), rng.gauss(), rng.gauss()) * noise
        out.positions[i] = ScanCompare.apply(pose, m.positions[i]) + e
    }
    return out
}

func pose(yawDegrees: Float, _ t: SIMD3<Float>) -> simd_float4x4 {
    ICPMath.translation(t) * ScanCompare.yawMatrix(rad(yawDegrees))
}

/// Largest distance between where the estimate and the truth put the room's corners and centre (B's world in).
func transformError(_ est: simd_float4x4, truth: simd_float4x4, poseB: simd_float4x4, spec: RoomSpec) -> (Float, Float) {
    var probes: [SIMD3<Float>] = []
    for i in 0..<8 {
        let x: Float = i & 1 == 0 ? 0 : spec.w
        let y: Float = i & 2 == 0 ? 0 : spec.h
        let z: Float = i & 4 == 0 ? 0 : spec.d
        probes.append(SIMD3<Float>(x, y, z))
    }
    probes.append(SIMD3<Float>(spec.w / 2, spec.h / 2, spec.d / 2))
    var worst: Float = 0
    for p in probes {
        let pb = ScanCompare.apply(poseB, p)
        worst = max(worst, simd_distance(ScanCompare.apply(est, pb), ScanCompare.apply(truth, pb)))
    }
    var dy = ScanCompare.yaw(of: est) - ScanCompare.yaw(of: truth)
    while dy > Float.pi { dy -= 2 * Float.pi }
    while dy < -Float.pi { dy += 2 * Float.pi }
    return (worst, abs(deg(dy)))
}

let poseA = pose(yawDegrees: 12, SIMD3<Float>(0.4, -1.45, -0.3))
let spacingA: Float = 0.045
let spacingB: Float = 0.05
let noise: Float = 0.005

struct CaseOutcome {
    var result: AlignmentResult
    var changes: ChangeMap?
    var a: Mesh
    var b: Mesh
    var error: Float
    var yawError: Float
    var seconds: Double
}

/// Builds both scans, aligns automatically, prints the outcome, and classifies B's vertices.
func runCase(_ name: String, specA: RoomSpec, specB: RoomSpec, yaw: Float, shift: SIMD3<Float>, classify: Bool = true) -> CaseOutcome? {
    print("\n== \(name)")
    let poseB = pose(yawDegrees: yaw, shift)
    let truth = poseA * poseB.inverse
    let a = place(buildRoom(specA, spacing: spacingA), poseA, noise: noise, seed: 11)
    let b = place(buildRoom(specB, spacing: spacingB), poseB, noise: noise, seed: 29)
    print("  triangles A \(a.triangleCount), B \(b.triangleCount)")
    let t0 = Date()
    guard let cmp = ScanComparison(positionsA: a.positions, indicesA: a.indices, positionsB: b.positions, indicesB: b.indices) else {
        check(false, "\(name): comparison could be prepared")
        return nil
    }
    let t1 = Date()
    let r = cmp.alignAutomatically()
    let t2 = Date()
    let (err, yawErr) = transformError(r.transform, truth: truth, poseB: poseB, spec: specA)
    let prepare = t1.timeIntervalSince(t0), align = t2.timeIntervalSince(t1)
    print("  prepare \(String(format: "%.2f", prepare)) s, align \(String(format: "%.2f", align)) s; \(r.candidates.count) candidates")
    let top = r.candidates.prefix(6).map { "\(Int(deg($0.yaw).rounded()))°:\(f($0.score, 2))" }.joined(separator: " ")
    print("  candidate scores (yaw:score) \(top)")
    print("  verdict \(r.verdict.rawValue), best \(f(r.bestScore)), second \(r.secondScore.map { f($0) } ?? "none"), within 2 cm \(f(r.fit.within2)), within 5 cm \(f(r.fit.within5)), rms \(f(r.fit.rms * 1000, 1)) mm, tilted \(r.tilted)")
    print("  error: \(f(err * 1000, 1)) mm at the room corners, yaw \(f(yawErr, 3))°")
    print("  reason: \(r.reason)")
    var changes: ChangeMap?
    var classifySeconds: Double = 0
    if classify {
        let t3 = Date()
        let c = cmp.changes(positionsB: b.positions, indicesB: b.indices, transform: r.transform)
        classifySeconds = Date().timeIntervalSince(t3)
        let names = ["green", "amber", "red", "grey"]
        let parts = (0..<4).map { "\(names[$0]) \(c.counts[$0]) (\(f(c.areas[$0], 2)) m²)" }.joined(separator: ", ")
        print("  classify \(String(format: "%.2f", classifySeconds)) s: \(parts); removed from A \(f(c.removedArea, 2)) m²")
        changes = c
    }
    return CaseOutcome(result: r, changes: changes, a: a, b: b, error: err, yawError: yawErr, seconds: prepare + align + classifySeconds)
}

func share(_ m: Mesh, _ c: ChangeMap, of cls: ChangeClass, where pick: (Int) -> Bool) -> Float {
    var total = 0, hit = 0
    for i in m.positions.indices where pick(i) {
        total += 1
        if c.classes[i] == cls.rawValue { hit += 1 }
    }
    return total > 0 ? Float(hit) / Float(total) : 0
}

// MARK: - Shared pieces: unchanged numbers for the camera refiner

print("== Shared grid and solver (CameraRefiner's numbers unchanged)")
do {
    // The solver CameraRefiner had before the move, copied verbatim.
    func referenceSolve6(_ a: [Double], _ b: [Double]) -> [Double]? {
        var m = a, r = b
        for col in 0..<6 {
            var piv = col
            for row in (col + 1)..<6 where abs(m[row * 6 + col]) > abs(m[piv * 6 + col]) { piv = row }
            guard abs(m[piv * 6 + col]) > 1e-12 else { return nil }
            if piv != col {
                for k in 0..<6 { m.swapAt(col * 6 + k, piv * 6 + k) }
                r.swapAt(col, piv)
            }
            for row in (col + 1)..<6 {
                let f = m[row * 6 + col] / m[col * 6 + col]
                guard f != 0 else { continue }
                for k in col..<6 { m[row * 6 + k] -= f * m[col * 6 + k] }
                r[row] -= f * r[col]
            }
        }
        var x = [Double](repeating: 0, count: 6)
        for row in stride(from: 5, through: 0, by: -1) {
            var s = r[row]
            for k in (row + 1)..<6 { s -= m[row * 6 + k] * x[k] }
            x[row] = s / m[row * 6 + row]
        }
        return x
    }
    var rng = Rng(state: 7)
    var identical = true
    for _ in 0..<200 {
        var a = (0..<36).map { _ in Double(rng.uniform() * 2 - 1) }
        for i in 0..<6 { a[i * 6 + i] += 3 }
        let b = (0..<6).map { _ in Double(rng.uniform() * 2 - 1) }
        guard let x = ICPMath.solve6(a, b), let y = referenceSolve6(a, b) else { identical = false; continue }
        if x != y { identical = false }
    }
    check(identical, "solve6 gives bit-identical answers to the refiner's old solver (200 random systems)")
    check(ICPMath.solve6([Double](repeating: 0, count: 36), [Double](repeating: 1, count: 6)) == nil, "solve6: singular system gives nil")
    let x4 = ICPMath.solve([4, 1, 0, 0, 1, 3, 0, 0, 0, 0, 2, 0, 0, 0, 0, 1], [1, 2, 3, 4], n: 4)
    let ok4 = x4.map { abs($0[0] - 1.0 / 11) < 1e-12 && abs($0[1] - 7.0 / 11) < 1e-12 && $0[2] == 1.5 && $0[3] == 4 } ?? false
    check(ok4, "solve(n: 4) on a known system")

    // The target the refiner builds: same centres, normals and grid cells as the code it replaced (copied here).
    let room = place(buildRoom(RoomSpec(), spacing: 0.08), poseA, noise: noise, seed: 3)
    let t = SurfaceTarget(positions: room.positions, indices: room.indices)
    var refCentres: [SIMD3<Float>] = [], refNormals: [SIMD3<Float>] = []
    var refFine: [Int64: [Int32]] = [:], refMedium: [Int64: [Int32]] = [:], refCoarse: [Int64: [Int32]] = [:]
    var seenMedium = Set<Int64>(), seenCoarse = Set<Int64>()
    func key(_ p: SIMD3<Float>, _ cell: Float) -> Int64 {
        SpatialGrid.key(Int(floor(p.x / cell)), Int(floor(p.y / cell)), Int(floor(p.z / cell)))
    }
    for tri in 0..<room.triangleCount {
        let a = room.positions[Int(room.indices[3 * tri])], b = room.positions[Int(room.indices[3 * tri + 1])], c = room.positions[Int(room.indices[3 * tri + 2])]
        let n = simd_cross(b - a, c - a)
        let len = simd_length(n)
        guard len > 1e-8 else { continue }
        let centre = (a + b + c) / 3
        let index = Int32(refCentres.count)
        refCentres.append(centre)
        refNormals.append(n / len)
        refFine[key(centre, 0.06), default: []].append(index)
        if seenMedium.insert(key(centre, 0.03)).inserted { refMedium[key(centre, 0.12), default: []].append(index) }
        if seenCoarse.insert(key(centre, 0.12)).inserted { refCoarse[key(centre, 0.5), default: []].append(index) }
    }
    let same = t.centres == refCentres && t.normals == refNormals && t.fine.cells == refFine
        && t.medium.cells == refMedium && t.coarse.cells == refCoarse && t.radii.isEmpty
    check(same, "SurfaceTarget: centres, normals and the three grids are exactly what the refiner built (\(t.centres.count) centres)")
    let p: SIMD3<Float> = refCentres[100] + SIMD3<Float>(0.01, -0.02, 0.015)
    var brute = -1
    var bd = Float.greatestFiniteMagnitude
    for (i, c) in refCentres.enumerated() where simd_distance_squared(c, p) < bd { bd = simd_distance_squared(c, p); brute = i }
    check(t.fine.nearest(p, maxDist: 0.06, in: t.centres) == brute, "SpatialGrid.nearest finds the true nearest centre")
}

// MARK: - Horn / Jacobi / level fit

print("\n== Fits from matching points")
do {
    // Jacobi on a known symmetric matrix: Q diag(3, 1, 2, 5) Qᵀ.
    let q = simd_quatd(angle: 0.7, axis: simd_normalize(SIMD3<Double>(1, 2, 3)))
    let r3 = simd_double3x3(q)
    var m3 = [Double](repeating: 0, count: 9)
    let diag: [Double] = [3, 1, 2]
    for r in 0..<3 { for c in 0..<3 { for k in 0..<3 { m3[r * 3 + c] += r3[k][r] * diag[k] * r3[k][c] } } }
    let e3 = ScanCompare.jacobiEigen(m3, n: 3)
    let sortedValues = e3.values.sorted()
    check(e3.values.count == 3 && abs(sortedValues[0] - 1) < 1e-9 && abs(sortedValues[1] - 2) < 1e-9 && abs(sortedValues[2] - 3) < 1e-9,
          "Jacobi 3×3: eigenvalues 1, 2, 3 recovered")
    var residual: Double = 0
    for col in 0..<3 {
        for r in 0..<3 {
            var av: Double = 0
            for c in 0..<3 { av += m3[r * 3 + c] * e3.vectors[c * 3 + col] }
            residual = max(residual, abs(av - e3.values[col] * e3.vectors[r * 3 + col]))
        }
    }
    check(residual < 1e-9, "Jacobi 3×3: A·v = λ·v for every pair (residual \(residual))")
    check(ScanCompare.jacobiEigen([1, 2, 3], n: 2).values.isEmpty, "Jacobi: wrong size gives nothing")

    var rng = Rng(state: 5)
    var worst: Float = 0
    let rotations: [(Float, SIMD3<Float>)] = [(0, SIMD3<Float>(0, 1, 0)), (rad(37), SIMD3<Float>(0, 1, 0)), (rad(143), SIMD3<Float>(1, 1, 0)),
                                              (rad(180), SIMD3<Float>(0, 0, 1)), (rad(200), SIMD3<Float>(0.3, -1, 0.2)), (rad(90), SIMD3<Float>(1, 0, 0))]
    for (angle, axis) in rotations {
        let truth = ICPMath.translation(SIMD3<Float>(1.5, -0.4, 2.2)) * simd_float4x4(simd_quatf(angle: angle, axis: simd_normalize(axis)))
        var from: [SIMD3<Float>] = []
        for _ in 0..<5 { from.append(SIMD3<Float>(rng.uniform() * 4, rng.uniform() * 3, rng.uniform() * 4)) }
        let to = from.map { ScanCompare.apply(truth, $0) }
        guard let est = ScanCompare.hornFit(from: from, to: to) else { worst = .infinity; continue }
        for p in from { worst = max(worst, simd_distance(ScanCompare.apply(est, p), ScanCompare.apply(truth, p))) }
    }
    check(worst < 1e-4, "Horn: six known rotations (0°, 37°, 143°, 180°, 200°, 90° about various axes) recovered (worst \(worst) m)")
    let three = [SIMD3<Float>(0, 0, 0), SIMD3<Float>(2, 0, 0), SIMD3<Float>(0, 1.5, 1)]
    let truth3 = pose(yawDegrees: 37, SIMD3<Float>(1, 0.2, -2))
    let est3 = ScanCompare.hornFit(from: three, to: three.map { ScanCompare.apply(truth3, $0) })
    check(est3.map { abs(deg(ScanCompare.yaw(of: $0)) - 37) < 1e-3 } ?? false, "Horn: three points are enough")
    let line = [SIMD3<Float>(0, 0, 0), SIMD3<Float>(1, 0, 0), SIMD3<Float>(2.5, 0, 0)]
    check(ScanCompare.hornFit(from: line, to: line.map { ScanCompare.apply(truth3, $0) }) == nil, "Horn: points in a line give nil (no crash)")
    check(ScanCompare.hornFit(from: three, to: Array(three.prefix(2))) == nil, "Horn: different counts give nil")
    check(ScanCompare.hornFit(from: [SIMD3<Float>(.nan, 0, 0)] + three.dropFirst(), to: three) == nil, "Horn: NaN gives nil")

    let two = [SIMD3<Float>(0, 0, 0), SIMD3<Float>(3, 1, 2)]
    let lev = ScanCompare.levelFit(from: two, to: two.map { ScanCompare.apply(truth3, $0) })
    var levErr: Float = .infinity
    if let lev { levErr = two.map { simd_distance(ScanCompare.apply(lev, $0), ScanCompare.apply(truth3, $0)) }.max() ?? .infinity }
    check(levErr < 1e-4, "level fit (turn about Y + shift) from two pairs (error \(levErr) m)")
    let stacked = [SIMD3<Float>(1, 0, 1), SIMD3<Float>(1, 2, 1)]
    check(ScanCompare.levelFit(from: stacked, to: stacked) == nil, "level fit: points straight above each other give nil")
    check(ScanCompare.levelFit(from: line, to: line.map { ScanCompare.apply(truth3, $0) }) != nil, "level fit: points in a (level) line are fine")
}

// MARK: - Degenerate inputs

print("\n== Degenerate inputs")
do {
    let room = place(buildRoom(RoomSpec(), spacing: 0.1), poseA, noise: noise, seed: 4)
    check(ScanComparison(positionsA: [], indicesA: [], positionsB: room.positions, indicesB: room.indices) == nil, "empty first scan: nil")
    check(ScanComparison(positionsA: room.positions, indicesA: room.indices, positionsB: [], indicesB: []) == nil, "empty second scan: nil")
    let tri: [SIMD3<Float>] = [SIMD3<Float>(0, 0, 0), SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 0, 1)]
    check(ScanComparison(positionsA: tri, indicesA: [0, 1, 2], positionsB: room.positions, indicesB: room.indices) == nil, "one-triangle scan: nil")
    check(ScanComparison(positionsA: room.positions, indicesA: room.indices + [UInt32(room.positions.count + 5), 0, 1],
                         positionsB: room.positions, indicesB: room.indices) == nil, "index out of range in the first scan: nil")
    var bad = room.positions
    bad[3] = SIMD3<Float>(.nan, 0, 0)
    check(ScanComparison(positionsA: bad, indicesA: room.indices, positionsB: room.positions, indicesB: room.indices) == nil, "NaN in the first scan: nil")
    let withNaN = ScanComparison(positionsA: room.positions, indicesA: room.indices, positionsB: bad, indicesB: room.indices)
    check(withNaN != nil, "NaN in the second scan: skipped, still prepared")
    if let cmp = withNaN {
        let m = cmp.alignManually(pointsA: [SIMD3<Float>(0, 0, 0)], pointsB: [SIMD3<Float>(0, 0, 0)])
        check(m.verdict == .failed, "manual with one point: failed, with a reason (\(m.reason))")
        let m2 = cmp.alignManually(pointsA: [SIMD3<Float>(0, 0, 0), SIMD3<Float>(0, 1, 0), SIMD3<Float>(0, 2, 0)],
                                   pointsB: [SIMD3<Float>(0, 0, 0), SIMD3<Float>(0, 1, 0), SIMD3<Float>(0, 2, 0)])
        check(m2.verdict == .failed, "manual with points straight above each other: failed (\(m2.reason))")
        let m3 = cmp.alignManually(pointsA: [SIMD3<Float>(0, 0, 0), SIMD3<Float>(3, 0, 0), SIMD3<Float>(0, 0, 3)],
                                   pointsB: [SIMD3<Float>(0, 0, 0), SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 0, 3)])
        check(m3.verdict == .failed, "manual with points that do not match: failed (\(m3.reason))")
        let ch = cmp.changes(positionsB: bad, indicesB: room.indices, transform: matrix_identity_float4x4)
        check(ch.classes.count == bad.count && ch.classes[3] == ChangeClass.noCounterpart.rawValue, "classifying a NaN vertex: grey, no crash")
    }
    // A flat floor only: no walls to turn by.
    var floorOnly = Builder(spacing: 0.05, keep: nil)
    floorOnly.rect(SIMD3<Float>(0, 0, 0), SIMD3<Float>(4, 0, 0), SIMD3<Float>(0, 0, 3), facing: SIMD3<Float>(0, 1, 0))
    let fl = floorOnly.mesh
    if let cmp = ScanComparison(positionsA: fl.positions, indicesA: fl.indices, positionsB: fl.positions, indicesB: fl.indices) {
        let r = cmp.alignAutomatically()
        check(r.verdict == .failed, "a bare floor: automatic alignment fails cleanly (\(r.reason))")
    } else {
        check(false, "a bare floor can be prepared")
    }
}

// MARK: - Saved comparison file

print("\n== compare-<id>.json")
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scan-compare-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var r = AlignmentResult()
    r.transform = pose(yawDegrees: 143, SIMD3<Float>(1, 2, 3))
    r.verdict = .good
    r.fit = CompareFit(within2: 0.8, within5: 0.95, rms: 0.01, samples: 10)
    let other = UUID()
    let saved = SavedComparison(otherID: other, result: r, changes: nil, date: Date(timeIntervalSince1970: 1_800_000_000))
    let url = dir.appendingPathComponent(SavedComparison.fileName(other: other))
    try? saved.save(to: url)
    let back = SavedComparison.load(url)
    check(back == saved, "save and load give the same record")
    check(back?.matrix.map { simd_distance(ScanCompare.apply($0, SIMD3<Float>(1, 1, 1)), ScanCompare.apply(r.transform, SIMD3<Float>(1, 1, 1))) < 1e-5 } ?? false,
          "the transform survives the round trip")
    let minimal = dir.appendingPathComponent("minimal.json")
    try? Data("{\"transform\":[1,0,0,0, 0,1,0,0, 0,0,1,0, 2,0,1,1], \"verdict\":\"good\", \"future\":42}".utf8).write(to: minimal)
    check(SavedComparison.load(minimal)?.matrix != nil, "a file with only a transform (and unknown keys) loads")
    let short = dir.appendingPathComponent("short.json")
    try? Data("{\"transform\":[1,0,0]}".utf8).write(to: short)
    check(SavedComparison.load(short) == nil, "a transform with too few numbers is ignored")
    let skew = dir.appendingPathComponent("skew.json")
    try? Data("{\"transform\":[2,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1]}".utf8).write(to: skew)
    check(SavedComparison.load(skew) == nil, "a transform that is not a rigid motion is ignored")
    let junk = dir.appendingPathComponent("junk.json")
    try? Data("not json".utf8).write(to: junk)
    check(SavedComparison.load(junk) == nil, "a damaged file is ignored")
    check(SavedComparison.load(dir.appendingPathComponent("missing.json")) == nil, "a missing file is nil")
    let badVerdict = dir.appendingPathComponent("verdict.json")
    try? Data("{\"transform\":[1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1], \"verdict\":\"perhaps\"}".utf8).write(to: badVerdict)
    print("  (an unknown verdict value makes the record unreadable: \(SavedComparison.load(badVerdict) == nil ? "ignored" : "loaded"))")
    try? FileManager.default.removeItem(at: dir)
}

// MARK: - Automatic alignment on synthetic rooms

let tolerance: Float = 0.01
let yawTolerance: Float = 0.5
var autoSummary: [String] = []
func summarize(_ name: String, _ o: CaseOutcome?, expectGood: Bool) {
    guard let o else { autoSummary.append("\(name): could not run"); return }
    let correct = o.error < tolerance && o.yawError < yawTolerance
    let line = "\(name): \(o.result.verdict.rawValue), error \(f(o.error * 1000, 1)) mm / \(f(o.yawError, 2))°, \(correct ? "correct" : "WRONG"), \(String(format: "%.1f", o.seconds)) s"
    autoSummary.append(line)
    if expectGood {
        check(correct, "\(name): transform within 1 cm and 0.5°")
        check(o.result.verdict == .good, "\(name): verdict good")
    } else {
        // A confident wrong answer is the failure to avoid.
        check(o.result.verdict != .good || correct, "\(name): not a confident wrong answer")
    }
}

let base = RoomSpec()
let turnCases: [(Float, SIMD3<Float>)] = [(37, SIMD3<Float>(2.1, 0.3, -1.7)), (143, SIMD3<Float>(-3.2, -0.2, 0.8)),
                                         (200, SIMD3<Float>(0.5, 0.1, 3.0))]
for (yaw, shift) in turnCases {
    let name = "same room, turned \(Int(yaw))°"
    let o = runCase(name, specA: base, specB: base, yaw: yaw, shift: shift)
    summarize(name, o, expectGood: true)
    if let o, let c = o.changes {
        let green = Float(c.counts[0]) / Float(max(1, o.b.positions.count))
        check(green > 0.97, "\(name): \(f(green * 100, 1))% of the vertices unchanged (green)")
        check(c.removedArea < 0.3, "\(name): nothing reported removed (\(f(c.removedArea, 2)) m²)")
        if yaw == 37 { check(o.seconds < 30, "a \(o.a.triangleCount + o.b.triangleCount)-triangle pair is prepared, aligned and classified in \(String(format: "%.1f", o.seconds)) s") }
    }
}

do {
    var moved = base
    moved.eastShift = 0.03
    let name = "east wall moved 3 cm"
    let o = runCase(name, specA: base, specB: moved, yaw: 37, shift: SIMD3<Float>(1.2, 0.2, -0.6))
    summarize(name, o, expectGood: true)
    if let o, let c = o.changes {
        let wallAmber = share(o.b, c, of: .minor) { o.b.tags[$0] == 1 }
        let restGreen = share(o.b, c, of: .unchanged) { o.b.room[$0].x < base.w - 0.1 }
        check(wallAmber > 0.9, "\(name): \(f(wallAmber * 100, 1))% of the moved wall amber")
        check(restGreen > 0.95, "\(name): \(f(restGreen * 100, 1))% of the rest green")
    }
}

do {
    var added = base
    added.extraBox = (SIMD3<Float>(2.0, 0, 3.0), SIMD3<Float>(2.6, 0.45, 3.5))
    let name = "new box in the second scan"
    let o = runCase(name, specA: base, specB: added, yaw: 143, shift: SIMD3<Float>(-1, 0, 2))
    summarize(name, o, expectGood: true)
    if let o, let c = o.changes {
        let boxRed = share(o.b, c, of: .changed) { o.b.tags[$0] == 2 && o.b.room[$0].y > 0.06 }
        let restGreen = share(o.b, c, of: .unchanged) { o.b.tags[$0] != 2 }
        check(boxRed > 0.95, "\(name): \(f(boxRed * 100, 1))% of the box (above 6 cm) red")
        check(restGreen > 0.97, "\(name): \(f(restGreen * 100, 1))% of the rest green")
    }
}

do {
    var removed = base
    removed.extraBox = (SIMD3<Float>(2.0, 0, 3.0), SIMD3<Float>(2.6, 0.45, 3.5))
    let name = "box taken away (in the first scan only)"
    let o = runCase(name, specA: removed, specB: base, yaw: 200, shift: SIMD3<Float>(0.3, 0, 0.3))
    summarize(name, o, expectGood: true)
    if let c = o?.changes {
        check(c.removedArea > 0.8 && c.removedArea < 1.6, "\(name): removed surface \(f(c.removedArea, 2)) m² (box faces ≈ 1.2 m², minus the bottom 5 cm)")
    }
}

do {
    var partial = base
    partial.keep = { $0.x < 0.6 * base.w }
    let name = "second scan covers 60% of the room"
    let o = runCase(name, specA: base, specB: partial, yaw: 37, shift: SIMD3<Float>(-0.8, 0.1, 1.9))
    summarize(name, o, expectGood: true)
    if let o, let c = o.changes {
        let n = Float(max(1, o.b.positions.count))
        let red = Float(c.counts[2]) / n, green = Float(c.counts[0]) / n
        check(green > 0.95 && red < 0.01, "\(name): \(f(green * 100, 1))% green, \(f(red * 100, 2))% red")
        check(c.removedArea < 0.5, "\(name): the part not scanned again is not reported removed (\(f(c.removedArea, 2)) m²)")
    }
}

do {
    var partial = base
    partial.keep = { $0.x > 0.4 * base.w }
    let name = "first scan covers 60%, second the whole room"
    let o = runCase(name, specA: partial, specB: base, yaw: 143, shift: SIMD3<Float>(0.8, 0, -1.1))
    // Here only about 60% of B can lie on A, so "uncertain" is acceptable; a wrong transform is not.
    summarize(name, o, expectGood: false)
    if let o { check(o.error < tolerance && o.yawError < yawTolerance, "\(name): transform within 1 cm and 0.5°") }
    if let o, let c = o.changes {
        let unseenGrey = share(o.b, c, of: .noCounterpart) { o.b.room[$0].x < 0.4 * base.w - 0.3 }
        check(unseenGrey > 0.9, "\(name): \(f(unseenGrey * 100, 1))% of the part the first scan never reached is grey, not red")
    }
}

do {
    var square = RoomSpec()
    square.w = 5; square.d = 5; square.door = false; square.table = false; square.cupboard = false
    let name = "plain square room (symmetric)"
    let o = runCase(name, specA: square, specB: square, yaw: 37, shift: SIMD3<Float>(1, 0, 1), classify: false)
    summarize(name, o, expectGood: false)
    if let o { check(o.result.verdict != .good, "\(name): verdict \(o.result.verdict.rawValue), not good") }
}

do {
    var plain = RoomSpec()
    plain.door = false; plain.table = false; plain.cupboard = false
    let name = "plain rectangular room (symmetric when turned 180°)"
    let o = runCase(name, specA: plain, specB: plain, yaw: 200, shift: SIMD3<Float>(-1, 0, 0.5), classify: false)
    summarize(name, o, expectGood: false)
    if let o { check(o.result.verdict != .good, "\(name): verdict \(o.result.verdict.rawValue), not good") }
}

// MARK: - Manual alignment

print("\n== Manual alignment (3 tapped points, 1.5 cm tapping error)")
do {
    let yaw: Float = 143
    let poseB = pose(yawDegrees: yaw, SIMD3<Float>(-3.2, -0.2, 0.8))
    let truth = poseA * poseB.inverse
    let a = place(buildRoom(base, spacing: spacingA), poseA, noise: noise, seed: 11)
    let b = place(buildRoom(base, spacing: spacingB), poseB, noise: noise, seed: 29)
    if let cmp = ScanComparison(positionsA: a.positions, indicesA: a.indices, positionsB: b.positions, indicesB: b.indices) {
        var rng = Rng(state: 99)
        let picks = [SIMD3<Float>(0, 0, 0), SIMD3<Float>(6, 2.6, 4.5), SIMD3<Float>(4.4, 0.75, 1.5)]
        func tap(_ p: SIMD3<Float>) -> SIMD3<Float> { p + SIMD3<Float>(rng.gauss(), rng.gauss(), rng.gauss()) * 0.015 }
        let onA = picks.map { tap(ScanCompare.apply(poseA, $0)) }
        let onB = picks.map { tap(ScanCompare.apply(poseB, $0)) }
        let t0 = Date()
        let r = cmp.alignManually(pointsA: onA, pointsB: onB)
        let (err, yawErr) = transformError(r.transform, truth: truth, poseB: poseB, spec: base)
        print("  \(String(format: "%.2f", Date().timeIntervalSince(t0))) s, verdict \(r.verdict.rawValue), within 2 cm \(f(r.fit.within2)), error \(f(err * 1000, 1)) mm, yaw \(f(yawErr, 3))°")
        check(err < tolerance && yawErr < yawTolerance, "manual: transform within 1 cm and 0.5° after ICP")
        check(r.verdict == .good, "manual: verdict good")
        // The symmetric room: hand-picked points settle what the automatic search cannot.
        var square = RoomSpec()
        square.w = 5; square.d = 5; square.door = false; square.table = false; square.cupboard = false
        let sa = place(buildRoom(square, spacing: spacingA), poseA, noise: noise, seed: 12)
        let pb = pose(yawDegrees: 37, SIMD3<Float>(1, 0, 1))
        let sb = place(buildRoom(square, spacing: spacingB), pb, noise: noise, seed: 30)
        if let sq = ScanComparison(positionsA: sa.positions, indicesA: sa.indices, positionsB: sb.positions, indicesB: sb.indices) {
            let sp = [SIMD3<Float>(0, 0, 0), SIMD3<Float>(5, 0, 0), SIMD3<Float>(5, 2.6, 5)]
            let r2 = sq.alignManually(pointsA: sp.map { tap(ScanCompare.apply(poseA, $0)) }, pointsB: sp.map { tap(ScanCompare.apply(pb, $0)) })
            let (e2, y2) = transformError(r2.transform, truth: poseA * pb.inverse, poseB: pb, spec: square)
            print("  square room by hand: verdict \(r2.verdict.rawValue), error \(f(e2 * 1000, 1)) mm, yaw \(f(y2, 3))°")
            check(e2 < tolerance && y2 < yawTolerance && r2.verdict == .good, "manual: the symmetric square room is aligned correctly by hand")
        }
        // A saved alignment is refined from where it was.
        let again = cmp.alignFrom(r.transform, method: .saved)
        let (e3, _) = transformError(again.transform, truth: truth, poseB: poseB, spec: base)
        check(e3 < tolerance && again.verdict == .good, "reopening from a saved transform: still within 1 cm (\(f(e3 * 1000, 1)) mm)")
    } else {
        check(false, "manual: comparison could be prepared")
    }
}

print("\n== Summary of the automatic alignment")
for line in autoSummary { print("  " + line) }

if failures > 0 {
    print("\n\(failures) check(s) failed")
    exit(1)
}
print("\nAll scan comparison checks passed")
