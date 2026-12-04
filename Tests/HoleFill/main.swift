// Checks the small-hole fill (plan A5). Built and run by CI on a Mac:
//   swiftc -O -wmo App/Sources/Process/HoleFill.swift Tests/HoleFill/main.swift -o hole-fill-test && ./hole-fill-test
//
// 1. A plane with a square hole: filled with a fan, closed, winding consistent, new vertex colour/normal/class right.
// 2. A hole larger than 0.25 m is left. 3. A hole across a 5 cm step is left (not flat).
// 4. A small open sheet with a small hole: the hole is filled, the sheet's own outer border never is, even though
//    the whole sheet passes the size, edge-count and flatness limits. A lone triangle is not doubled.
// 5. A triangular hole gets one triangle and no new vertex. 6. Two holes touching at one vertex (bow-tie) are left.
// 7. Meshes with nothing to fill come back byte for byte the same. 8. Empty or broken input does not crash.
// 9. A 100k-triangle grid with 50 holes is filled quickly.

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

struct Mesh {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var colors: [SIMD3<UInt8>] = []
    var indices: [UInt32] = []
    var classes: [UInt8] = []
    var triangleCount: Int { indices.count / 3 }

    mutating func fill() -> HoleFill.Report {
        var p = positions, n = normals, c = colors, i = indices, f = classes
        let r = HoleFill.fill(positions: &p, normals: &n, colors: &c, indices: &i, faceClasses: &f)
        positions = p; normals = n; colors = c; indices = i; classes = f
        return r
    }
}

/// A grid of cols × rows square cells, `spacing` apart, in the x-y plane, facing +z (two triangles per cell,
/// a-b-d and a-d-c). `height(i)` gives the (x, z) of column i (default: x = i·spacing, z = 0). `keep(i, j, k)` says
/// whether triangle k (0 or 1) of cell (i, j) is kept.
func grid(cols: Int, rows: Int, spacing: Float,
          column: ((Int) -> SIMD2<Float>)? = nil,
          keep: (Int, Int, Int) -> Bool = { _, _, _ in true }) -> Mesh {
    var m = Mesh()
    for j in 0...rows {
        for i in 0...cols {
            let xz: SIMD2<Float> = column?(i) ?? SIMD2<Float>(Float(i) * spacing, 0)
            m.positions.append(SIMD3<Float>(xz.x, Float(j) * spacing, xz.y))
            m.normals.append(SIMD3<Float>(0, 0, 1))
            m.colors.append(SIMD3<UInt8>(UInt8(min(255, i * 10)), UInt8(min(255, j * 10)), 100))
        }
    }
    for j in 0..<rows {
        for i in 0..<cols {
            let a = UInt32(j * (cols + 1) + i)
            let b = a + 1
            let c = a + UInt32(cols + 1)
            let d = c + 1
            if keep(i, j, 0) { m.indices += [a, b, d]; m.classes.append(2) }
            if keep(i, j, 1) { m.indices += [a, d, c]; m.classes.append(2) }
        }
    }
    return m
}

/// Directed edges used by exactly one triangle.
func boundary(_ m: Mesh) -> [(UInt32, UInt32)] {
    var uses: [UInt64: Int] = [:]
    var directed: [UInt64: (UInt32, UInt32)] = [:]
    for t in 0..<m.triangleCount {
        for k in 0..<3 {
            let a = m.indices[3 * t + k], b = m.indices[3 * t + (k + 1) % 3]
            let key = UInt64(min(a, b)) << 32 | UInt64(max(a, b))
            uses[key, default: 0] += 1
            directed[key] = (a, b)
        }
    }
    return uses.filter { $0.value == 1 }.compactMap { directed[$0.key] }
}

/// Every edge used by at most two triangles, and by two only in opposite directions.
func manifoldAndConsistent(_ m: Mesh) -> Bool {
    var seen: [UInt64: Int] = [:]
    for t in 0..<m.triangleCount {
        for k in 0..<3 {
            let a = m.indices[3 * t + k], b = m.indices[3 * t + (k + 1) % 3]
            let key = UInt64(a) << 32 | UInt64(b)
            seen[key, default: 0] += 1
            if seen[key]! > 1 { return false }              // same direction twice: inconsistent or non-manifold
        }
    }
    return true
}

/// No triangle with a repeated vertex, (near) zero area, or the same three vertices as another.
func noDegenerateOrDuplicate(_ m: Mesh) -> Bool {
    var sets = Set<SIMD3<UInt32>>()
    for t in 0..<m.triangleCount {
        let a = m.indices[3 * t], b = m.indices[3 * t + 1], c = m.indices[3 * t + 2]
        if a == b || b == c || a == c { return false }
        let pa = m.positions[Int(a)], pb = m.positions[Int(b)], pc = m.positions[Int(c)]
        if simd_length(simd_cross(pb - pa, pc - pa)) < 1e-7 { return false }
        let lo = min(a, b, c), hi = max(a, b, c), mid = a ^ b ^ c ^ lo ^ hi
        if !sets.insert(SIMD3<UInt32>(lo, mid, hi)).inserted { return false }
    }
    return true
}

/// Every triangle's normal points to +z (for flat test meshes).
func allFacingUp(_ m: Mesh) -> Bool {
    for t in 0..<m.triangleCount {
        let a = m.positions[Int(m.indices[3 * t])]
        let b = m.positions[Int(m.indices[3 * t + 1])]
        let c = m.positions[Int(m.indices[3 * t + 2])]
        if simd_cross(b - a, c - a).z <= 0 { return false }
    }
    return true
}

func bytes<T>(_ a: [T]) -> Data { a.withUnsafeBufferPointer { Data(buffer: $0) } }
func sameBytes(_ x: Mesh, _ y: Mesh) -> Bool {
    bytes(x.positions) == bytes(y.positions) && bytes(x.normals) == bytes(y.normals)
        && bytes(x.colors) == bytes(y.colors) && bytes(x.indices) == bytes(y.indices) && bytes(x.classes) == bytes(y.classes)
}

func onOuterBorder(_ p: SIMD3<Float>, size: Float) -> Bool {
    let e: Float = 1e-5
    return abs(p.x) < e || abs(p.y) < e || abs(p.x - size) < e || abs(p.y - size) < e
}

// MARK: 1. Square hole

print("1. Plane with a square hole")
do {
    // 0.5 m plane of 10 × 10 cells; cells 4-5 × 4-5 removed: a 10 cm square hole with 8 rim edges.
    var m = grid(cols: 10, rows: 10, spacing: 0.05) { i, j, _ in !((4...5).contains(i) && (4...5).contains(j)) }
    let before = m.triangleCount
    let vertsBefore = m.positions.count
    let r = m.fill()
    print("   " + r.summary)
    check(r.holesFilled == 1, "one hole filled (got \(r.holesFilled))")
    check(r.trianglesAdded == 8 && m.triangleCount == before + 8, "8 triangles added (got \(r.trianglesAdded))")
    check(r.verticesAdded == 1 && m.positions.count == vertsBefore + 1, "one centre vertex added")
    check(r.filledTriangles == before..<(before + 8), "filled triangles are the last 8 (\(r.filledTriangles))")
    let centre = m.positions.last ?? .zero
    check(simd_distance(centre, SIMD3<Float>(0.25, 0.25, 0)) < 1e-5, "centre vertex at the hole's centre (\(centre))")
    let rest = boundary(m)
    let inside = rest.filter { !onOuterBorder(m.positions[Int($0.0)], size: 0.5) || !onOuterBorder(m.positions[Int($0.1)], size: 0.5) }
    check(inside.isEmpty, "no boundary edges left inside the plane (\(inside.count))")
    check(rest.count == 40, "outer border untouched: 40 boundary edges (got \(rest.count))")
    check(manifoldAndConsistent(m), "every edge used at most twice, in opposite directions")
    check(allFacingUp(m), "all triangles, old and new, face +z (signed normals agree)")
    check(noDegenerateOrDuplicate(m), "no degenerate or duplicate triangles")
    check(m.normals.count == m.positions.count && m.normals.last == SIMD3<Float>(0, 0, 1), "new normal is the plane normal")
    // Rim vertices are columns 4-6 and rows 4-6 except the centre: their colours average (50, 50, 100).
    check(m.colors.count == m.positions.count && m.colors.last == SIMD3<UInt8>(50, 50, 100),
          "new colour is the rim average (\(String(describing: m.colors.last)))")
    check(m.classes.count == m.triangleCount && m.classes.suffix(8).allSatisfy { $0 == 2 }, "new triangles take the rim's class")

    // Normals stored the other way round from the winding: the new normal follows the stored ones.
    var flipped = grid(cols: 10, rows: 10, spacing: 0.05) { i, j, _ in !((4...5).contains(i) && (4...5).contains(j)) }
    flipped.normals = flipped.normals.map { -$0 }
    _ = flipped.fill()
    check(flipped.normals.last == SIMD3<Float>(0, 0, -1), "new normal oriented like the neighbours' normals")

    // Without colours, normals or classes the fill still works and leaves those arrays empty.
    var bare = grid(cols: 10, rows: 10, spacing: 0.05) { i, j, _ in !((4...5).contains(i) && (4...5).contains(j)) }
    bare.normals = []; bare.colors = []; bare.classes = []
    let rb = bare.fill()
    check(rb.holesFilled == 1 && bare.normals.isEmpty && bare.colors.isEmpty && bare.classes.isEmpty,
          "without attributes: filled, attribute arrays left empty")
}

// MARK: 2. Large hole

print("2. Hole larger than 0.25 m")
do {
    // 1 m plane, 6 × 6 cells removed: a 30 cm hole (24 rim edges, under the edge limit).
    let m0 = grid(cols: 20, rows: 20, spacing: 0.05) { i, j, _ in !((7...12).contains(i) && (7...12).contains(j)) }
    var m = m0
    let r = m.fill()
    print("   " + r.summary)
    check(r.holesFilled == 0 && r.tooLarge == 1, "left as too large (filled \(r.holesFilled), too large \(r.tooLarge))")
    check(sameBytes(m, m0), "mesh unchanged")
}

// MARK: 3. Step

print("3. Hole across a 5 cm step")
do {
    // A floor with a vertical 5 cm riser at x = 0.2 m: columns 0-8 at z = 0 (x = 0 … 0.2), columns 9-10 up the riser
    // (x = 0.2, z = 0.025 and 0.05), then the upper floor at z = 0.05 from x = 0.225.
    func column(_ i: Int) -> SIMD2<Float> {
        let s: Float = 0.025
        if i <= 8 { return SIMD2<Float>(Float(i) * s, 0) }
        if i == 9 { return SIMD2<Float>(0.2, 0.025) }
        if i == 10 { return SIMD2<Float>(0.2, 0.05) }
        return SIMD2<Float>(0.2 + Float(i - 10) * s, 0.05)
    }
    // Cells 6-12 × 4-7 removed: the hole runs from x = 0.15 on the lower floor over the riser to x = 0.275.
    let m0 = grid(cols: 20, rows: 12, spacing: 0.025, column: column) { i, j, _ in
        !((6...12).contains(i) && (4...7).contains(j))
    }
    var m = m0
    let r = m.fill()
    print("   " + r.summary)
    check(r.holesFilled == 0 && r.notFlat == 1, "left as not flat (filled \(r.holesFilled), not flat \(r.notFlat))")
    check(sameBytes(m, m0), "mesh unchanged")

    // Control: the same hole entirely on the lower floor is filled.
    var low = grid(cols: 20, rows: 12, spacing: 0.025, column: column) { i, j, _ in
        !((1...6).contains(i) && (4...7).contains(j))
    }
    let rl = low.fill()
    check(rl.holesFilled == 1, "control: a hole of the same size on one level is filled")
}

// MARK: 4. Open sheet

print("4. Small open sheet: its hole is filled, its outer border never")
do {
    // A 16 cm sheet (4 × 4 cells of 4 cm): its outer border is 16 edges, 0.23 m across and flat, so it passes the
    // size and flatness limits and only the hole-or-border test can stop it being capped.
    var m = grid(cols: 4, rows: 4, spacing: 0.04) { i, j, _ in !((1...2).contains(i) && (1...2).contains(j)) }
    let before = m.triangleCount
    let r = m.fill()
    print("   " + r.summary)
    check(r.holesFilled == 1 && r.trianglesAdded == 8, "the inner hole is filled (filled \(r.holesFilled), triangles \(r.trianglesAdded))")
    check(r.notHole == 1, "the outer border is recognised as a border (\(r.notHole))")
    check(m.triangleCount == before + 8, "nothing else added")
    let rest = boundary(m)
    check(rest.count == 16 && rest.allSatisfy { onOuterBorder(m.positions[Int($0.0)], size: 0.16) && onOuterBorder(m.positions[Int($0.1)], size: 0.16) },
          "the 16 outer border edges are still open (\(rest.count))")
    check(manifoldAndConsistent(m) && allFacingUp(m) && noDegenerateOrDuplicate(m), "consistent, facing up, no degenerate triangles")

    // The same sheet without a hole: nothing at all is added.
    let s0 = grid(cols: 4, rows: 4, spacing: 0.04)
    var s = s0
    let rs = s.fill()
    check(rs.holesFilled == 0 && rs.notHole == 1, "sheet without a hole: border left (filled \(rs.holesFilled))")
    check(sameBytes(s, s0), "sheet without a hole: unchanged byte for byte")

    // Also with the sheet tilted and wound the other way (facing −z): the border is still left alone.
    var t0 = grid(cols: 4, rows: 4, spacing: 0.04)
    for k in 0..<t0.triangleCount { t0.indices.swapAt(3 * k + 1, 3 * k + 2) }
    t0.positions = t0.positions.map { SIMD3<Float>($0.x, $0.y * 0.8, $0.y * 0.6) }
    var t = t0
    let rt = t.fill()
    check(rt.holesFilled == 0 && sameBytes(t, t0), "tilted, reversed sheet: border left, unchanged")

    // A lone triangle: its three edges form a 3-edge loop, which must not get a back-to-back twin.
    var lone = Mesh()
    lone.positions = [SIMD3<Float>(0, 0, 0), SIMD3<Float>(0.05, 0, 0), SIMD3<Float>(0, 0.05, 0)]
    lone.indices = [0, 1, 2]
    let lone0 = lone
    let rlone = lone.fill()
    check(rlone.holesFilled == 0 && sameBytes(lone, lone0), "a lone triangle is not doubled")
}

// MARK: 5. Triangle hole

print("5. Triangular hole")
do {
    // Triangle a-b-d of cell (2, 2) removed.
    let full = grid(cols: 6, rows: 6, spacing: 0.05)
    var m = grid(cols: 6, rows: 6, spacing: 0.05) { i, j, k in !(i == 2 && j == 2 && k == 0) }
    let before = m.triangleCount
    let vertsBefore = m.positions.count
    let r = m.fill()
    print("   " + r.summary)
    check(r.holesFilled == 1 && r.trianglesAdded == 1 && m.triangleCount == before + 1, "one triangle added")
    check(r.verticesAdded == 0 && m.positions.count == vertsBefore && m.normals.count == vertsBefore && m.colors.count == vertsBefore,
          "no new vertex")
    check(boundary(m).count == boundary(full).count, "only the outer border is open")
    check(manifoldAndConsistent(m) && allFacingUp(m) && noDegenerateOrDuplicate(m), "consistent, facing up, no degenerate triangles")
    // The new triangle is the removed one (same vertices, same winding up to rotation).
    let new = Array(m.indices.suffix(3))
    let removed: [UInt32] = [2 * 7 + 2, 2 * 7 + 3, 3 * 7 + 3]
    let rotations = [new, [new[1], new[2], new[0]], [new[2], new[0], new[1]]]
    check(rotations.contains(removed), "it is the missing triangle, wound the same way (\(new))")
}

// MARK: 6. Bow-tie

print("6. Two holes touching at one vertex")
do {
    // Cells (2, 2) and (3, 3) removed: the two square holes share vertex (3, 3).
    let m0 = grid(cols: 8, rows: 8, spacing: 0.05) { i, j, _ in !((i == 2 && j == 2) || (i == 3 && j == 3)) }
    var m = m0
    let r = m.fill()
    print("   " + r.summary)
    check(r.holesFilled == 0 && r.junction >= 1, "left (filled \(r.holesFilled), at junctions \(r.junction))")
    check(sameBytes(m, m0), "mesh unchanged")

    // Control: the same two holes one cell further apart are both filled.
    var apart = grid(cols: 8, rows: 8, spacing: 0.05) { i, j, _ in !((i == 2 && j == 2) || (i == 4 && j == 4)) }
    let ra = apart.fill()
    check(ra.holesFilled == 2, "control: two separate holes are both filled (\(ra.holesFilled))")
}

// MARK: 7. Nothing to fill

print("7. Meshes with no holes")
do {
    // A closed octahedron, wound outwards.
    var o = Mesh()
    o.positions = [SIMD3<Float>(1, 0, 0), SIMD3<Float>(-1, 0, 0), SIMD3<Float>(0, 1, 0),
                   SIMD3<Float>(0, -1, 0), SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 0, -1)].map { $0 * 0.05 }
    o.indices = [0, 2, 4, 2, 1, 4, 1, 3, 4, 3, 0, 4, 2, 0, 5, 1, 2, 5, 3, 1, 5, 0, 3, 5]
    o.normals = o.positions.map { simd_normalize($0) }
    o.colors = Array(repeating: SIMD3<UInt8>(1, 2, 3), count: 6)
    o.classes = Array(repeating: 1, count: 8)
    check(manifoldAndConsistent(o) && boundary(o).isEmpty, "test octahedron is closed and consistent")
    let o0 = o
    let r = o.fill()
    check(r.loopsFound == 0 && r.holesFilled == 0, "no loops found")
    check(sameBytes(o, o0), "closed mesh unchanged byte for byte")

    // A large plane without holes (its border is too large anyway).
    let p0 = grid(cols: 10, rows: 10, spacing: 0.05)
    var p = p0
    _ = p.fill()
    check(sameBytes(p, p0), "plane without holes unchanged byte for byte")
}

// MARK: 8. Empty and broken input

print("8. Empty and broken input")
do {
    var e = Mesh()
    let r = e.fill()
    check(r.loopsFound == 0 && r.holesFilled == 0 && e.positions.isEmpty && e.indices.isEmpty, "empty mesh: nothing, no crash")
    var v = Mesh()
    v.positions = [SIMD3<Float>(0, 0, 0)]
    let rv = v.fill()
    check(rv.holesFilled == 0, "vertices without triangles: nothing, no crash")
    var bad = grid(cols: 4, rows: 4, spacing: 0.05) { i, j, _ in !(i == 1 && j == 1) }
    bad.indices[0] = 999
    let bad0 = bad
    let rbad = bad.fill()
    check(rbad.holesFilled == 0 && sameBytes(bad, bad0), "index out of range: left alone, no crash")
    var odd = grid(cols: 4, rows: 4, spacing: 0.05) { i, j, _ in !(i == 1 && j == 1) }
    odd.indices.removeLast()
    let odd0 = odd
    let rodd = odd.fill()
    check(rodd.holesFilled == 0 && sameBytes(odd, odd0), "index count not a multiple of 3: left alone, no crash")
    var collapsed = grid(cols: 4, rows: 4, spacing: 0.05) { i, j, _ in !(i == 1 && j == 1) }
    collapsed.indices += [0, 0, 1]
    collapsed.classes.append(0)
    let rc = collapsed.fill()
    check(rc.holesFilled == 1, "a collapsed triangle elsewhere in the input: no crash, the hole is still filled")
}

// MARK: 9. Speed

print("9. 100k-triangle grid with 50 holes")
do {
    // 226 × 226 cells of 2 cm (102 152 triangles before the holes, 101 752 after); 2 × 2-cell holes every 30 cells, the first 50 of them.
    var holes = Set<SIMD2<Int32>>()
    outer: for a in 0..<7 {
        for b in 0..<8 {
            if holes.count == 50 { break outer }
            holes.insert(SIMD2<Int32>(Int32(10 + 30 * a), Int32(10 + 30 * b)))
        }
    }
    var m = grid(cols: 226, rows: 226, spacing: 0.02) { i, j, _ in
        let hi = Int32(i - i % 2), hj = Int32(j - j % 2)
        return !holes.contains(SIMD2<Int32>(hi, hj))
    }
    let tris = m.triangleCount
    let start = Date()
    let r = m.fill()
    let took = Date().timeIntervalSince(start)
    print("   \(tris) triangles: " + r.summary)
    print("   took \(String(format: "%.3f", took)) s")
    check(tris > 100_000, "grid has over 100k triangles (\(tris))")
    check(r.holesFilled == 50 && r.trianglesAdded == 400, "all 50 holes filled (\(r.holesFilled), \(r.trianglesAdded) triangles)")
    check(took < 1.0, "under a second (\(String(format: "%.3f", took)) s)")
    check(manifoldAndConsistent(m) && allFacingUp(m), "result consistent and facing up")
}

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All hole fill checks passed")
