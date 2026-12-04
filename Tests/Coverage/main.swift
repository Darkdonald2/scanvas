// Checks the coverage model (plan A3). Built and run by CI on a Mac:
//   swiftc -O -wmo App/Sources/Process/Coverage.swift Tests/Coverage/main.swift -o coverage-test && ./coverage-test
// (-wmo, as the app's Release build does, so the generic depth sampler is specialised across files.)
//
// A synthetic wall (the plane z = wallZ, facing +z) is photographed from known places, and the levels must come
// out exactly as CoverageLimits defines them: head-on at 1 m is good (score 1); head-on at 5 m is weak (distance
// term 0.3); at 80 degrees from 1 m is weak (angle term 0.3); a blurred photo scores half; unseen cells are none.

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}
func near(_ a: Float, _ b: Float, _ tol: Float = 1e-3) -> Bool { abs(a - b) <= tol }

// The wall sits in the middle of a cell layer, so noise-free samples never straddle a cell boundary in z.
let wallZ: Float = -2.05
let normal = SIMD3<Float>(0, 0, 1)
// Centre of the patch the tests look at: the middle of one cell.
let centre = SIMD3<Float>(0.05, 1.05, wallZ)

/// Points on the wall within `half` metres of `c`, every `spacing` metres.
func patch(_ c: SIMD3<Float>, half: Float = 0.3, spacing: Float = 0.02) -> [SIMD3<Float>] {
    var pts: [SIMD3<Float>] = []
    let n = Int((2 * half / spacing).rounded())
    for j in 0...n {
        for i in 0...n {
            let x: Float = c.x - half + Float(i) * spacing
            let y: Float = c.y - half + Float(j) * spacing
            pts.append(SIMD3<Float>(x, y, wallZ))
        }
    }
    return pts
}
func normals(_ count: Int) -> [SIMD3<Float>] { [SIMD3<Float>](repeating: normal, count: count) }

// Only the tiny patch around the centre for the angle test, so every point's angle stays near 80 degrees.
let small = patch(centre, half: 0.04, spacing: 0.02)
let big = patch(centre)

print("Scoring terms")
check(near(Coverage.distanceTerm(1.0), 1), "distance 1 m -> 1")
check(near(Coverage.distanceTerm(1.5), 1), "distance 1.5 m -> 1")
check(near(Coverage.distanceTerm(2.75), 0.65), "distance 2.75 m -> 0.65 (half way down to 0.3)")
check(near(Coverage.distanceTerm(4.0), CoverageLimits.farTerm), "distance 4 m -> farTerm")
check(near(Coverage.distanceTerm(5.0), CoverageLimits.farTerm), "distance 5 m -> farTerm")
check(Coverage.distanceTerm(7.0) == 0, "distance 7 m -> 0 (beyond maxDistance)")
func cosd(_ deg: Float) -> Float { cos(deg * Float.pi / 180) }
check(near(Coverage.angleTerm(1), 1), "angle 0 deg -> 1")
check(near(Coverage.angleTerm(cosd(30)), 1), "angle 30 deg -> 1")
check(near(Coverage.angleTerm(cosd(50)), 0.65), "angle 50 deg -> 0.65")
check(near(Coverage.angleTerm(cosd(80)), CoverageLimits.obliqueTerm), "angle 80 deg -> obliqueTerm")
check(Coverage.angleTerm(cosd(88)) == 0, "angle 88 deg -> 0")
check(Coverage.angleTerm(cosd(120)) == 0, "seen from behind -> 0")
check(Coverage.level(0.6) == .good && Coverage.level(0.59) == .weak, "good from 0.6")
check(Coverage.level(0.25) == .weak && Coverage.level(0.24) == Coverage.Level.none, "weak from 0.25")

print("Wall head-on from 1 m, sharp")
do {
    let c = Coverage()
    let cam = centre + normal * 1.0
    c.add(points: big, normals: normals(big.count), camera: cam, sharp: true)
    check(near(c.score(at: centre), 1), "score at centre is 1 (got \(c.score(at: centre)))")
    check(c.level(at: centre) == .good, "centre is good")
    check(c.state(at: centre) == .good, "state(at:) agrees")
    check(c.level(at: SIMD3<Float>(5, 5, 5)) == Coverage.Level.none, "unseen far cell is none")
    let off = centre + normal * 0.3   // three cells in front of the wall: neither its cell nor a neighbour
    check(c.level(at: off) == Coverage.Level.none, "cell 30 cm in front of the wall is none")
    let beside = centre + normal * 0.1   // the face neighbour of a wall cell borrows its level
    check(c.level(at: beside) == .good, "face neighbour of a seen cell borrows its level")
}

print("Wall head-on from 5 m")
do {
    let c = Coverage()
    c.add(points: big, normals: normals(big.count), camera: centre + normal * 5.0, sharp: true)
    check(near(c.score(at: centre), CoverageLimits.farTerm), "score at centre is farTerm 0.3 (got \(c.score(at: centre)))")
    check(c.level(at: centre) == .weak, "5 m head-on is weak")
}

print("Wall at 80 degrees from 1 m")
do {
    let c = Coverage()
    let a: Float = 80 * Float.pi / 180
    let dir = SIMD3<Float>(sin(a), 0, cos(a))
    c.add(points: small, normals: normals(small.count), camera: centre + dir * 1.0, sharp: true)
    check(near(c.score(at: centre), CoverageLimits.obliqueTerm), "score at centre is obliqueTerm 0.3 (got \(c.score(at: centre)))")
    check(c.level(at: centre) == .weak, "80 degrees is weak")
    let g: Float = 88 * Float.pi / 180
    let c2 = Coverage()
    c2.add(points: small, normals: normals(small.count), camera: centre + SIMD3<Float>(sin(g), 0, cos(g)), sharp: true)
    check(c2.level(at: centre) == Coverage.Level.none, "88 degrees (grazing) is none")
    let c3 = Coverage()
    c3.add(points: small, normals: normals(small.count), camera: centre - normal * 1.0, sharp: true)
    check(c3.level(at: centre) == Coverage.Level.none, "seen from behind is none")
}

print("Sharp versus blurred photo")
do {
    let sharp = Coverage(), blurred = Coverage()
    let cam = centre + normal * 1.0
    sharp.add(points: big, normals: normals(big.count), camera: cam, sharp: true)
    blurred.add(points: big, normals: normals(big.count), camera: cam, sharp: false)
    check(blurred.score(at: centre) < sharp.score(at: centre), "blurred scores lower than sharp")
    check(near(blurred.score(at: centre), CoverageLimits.unsharpFactor), "blurred at 1 m scores unsharpFactor 0.5")
    check(blurred.level(at: centre) == .weak, "blurred at 1 m is weak")
    // The best photo wins: a later sharp photo lifts the cell, a later worse one does not lower it.
    blurred.add(points: big, normals: normals(big.count), camera: cam, sharp: true)
    check(blurred.level(at: centre) == .good, "a sharp photo afterwards lifts it to good")
    blurred.add(points: big, normals: normals(big.count), camera: centre + normal * 5.0, sharp: false)
    check(blurred.level(at: centre) == .good, "a worse photo afterwards does not lower it")
}

print("Nil normals")
do {
    let c = Coverage()
    let cam = centre + normal * 1.0
    c.add(points: big, normals: nil, camera: cam, sharp: true)
    check(c.level(at: centre) == .good, "no normals, no forward: angle term 1, good at 1 m")
    let c2 = Coverage()
    let a: Float = 80 * Float.pi / 180
    let forward = SIMD3<Float>(sin(a), 0, -cos(a))   // looking 80 degrees away from the centre
    c2.add(points: small, normals: nil, camera: cam, sharp: true, forward: forward)
    check(c2.level(at: centre) == .weak, "no normals: ray 80 degrees off the camera's forward is weak")
}

print("Summary")
do {
    let c = Coverage()
    // Left half seen head-on from 1 m (good), right half from 5 m (weak), plus far unseen vertices.
    let left = big.filter { $0.x < centre.x - 0.1 }
    let right = big.filter { $0.x > centre.x + 0.1 }
    c.add(points: left, normals: normals(left.count), camera: centre + normal * 1.0, sharp: true)
    c.add(points: right, normals: normals(right.count), camera: centre + normal * 5.0, sharp: true)
    // Vertices at cell centres: one per seen cell plus 7 unseen ones.
    let goodVerts: [SIMD3<Float>] = [SIMD3<Float>(-0.15, 1.05, wallZ), SIMD3<Float>(-0.15, 1.15, wallZ), SIMD3<Float>(-0.15, 0.95, wallZ)]
    let weakVerts: [SIMD3<Float>] = [SIMD3<Float>(0.25, 1.05, wallZ), SIMD3<Float>(0.25, 1.15, wallZ)]
    var noneVerts: [SIMD3<Float>] = []
    for k in 0..<7 { noneVerts.append(SIMD3<Float>(3 + Float(k), 0, 0)) }
    let all = goodVerts + weakVerts + noneVerts
    let s = c.summary(over: all)
    check(s.good == 3 && s.weak == 2 && s.none == 7, "summary 3 good, 2 weak, 7 none (got \(s.good), \(s.weak), \(s.none))")
    check(s.good + s.weak + s.none == all.count, "summary adds up to the vertex count")
    let s2 = c.summary(over: big)
    check(s2.good + s2.weak + s2.none == big.count, "summary over the wall adds up (\(s2.good)+\(s2.weak)+\(s2.none)=\(big.count))")
    check(s2.good > 0 && s2.weak > 0, "both halves show up in the wall summary")
}

print("Version")
do {
    let c = Coverage()
    let v0 = c.version
    let cam = centre + normal * 1.0
    c.add(points: big, normals: normals(big.count), camera: centre + normal * 5.0, sharp: true)
    let v1 = c.version
    check(v1 > v0, "none -> weak increases version")
    c.add(points: big, normals: normals(big.count), camera: centre + normal * 5.0, sharp: true)
    check(c.version == v1, "the same photo again leaves version alone")
    c.add(points: big, normals: normals(big.count), camera: centre + normal * 3.5, sharp: true)
    check(c.version == v1, "a better score within the same level (weak) leaves version alone")
    c.add(points: big, normals: normals(big.count), camera: cam, sharp: true)
    let v2 = c.version
    check(v2 > v1, "weak -> good increases version")
    c.add(points: big, normals: normals(big.count), camera: centre + normal * 5.0, sharp: false)
    check(c.version == v2, "a worse photo leaves version alone")
    c.add(points: [], normals: [], camera: cam, sharp: true)
    check(c.version == v2, "an empty photo leaves version alone")
    c.reset()
    check(c.version > v2, "reset of a non-empty model increases version")
    check(c.level(at: centre) == Coverage.Level.none && c.cellCount == 0, "reset empties the model")
}

print("Depth samples (unprojection)")
do {
    let w = 256, h = 192
    let fx: Float = 200, fy: Float = 200, cx: Float = 128, cy: Float = 96
    let flat = [Float](repeating: 1.0, count: w * h)
    let ident = matrix_identity_float4x4
    let s = Coverage.depthSamples(depth: flat, width: w, height: h, fx: fx, fy: fy, cx: cx, cy: cy, cameraToWorld: ident)
    let expected = ((w - 2 * 4 - 1) / 4 + 1) * ((h - 2 * 4 - 1) / 4 + 1)
    check(s.points.count == expected && s.normals.count == expected, "flat depth: \(s.points.count) samples, \(expected) expected")
    check(s.points.count >= 2000 && s.points.count <= 4000, "a few thousand samples per photo")
    check(s.points.allSatisfy { near($0.z, -1) }, "flat depth 1 m: every point at z = -1 (camera looks down -z)")
    check(s.normals.allSatisfy { simd_dot($0, SIMD3<Float>(0, 0, 1)) > 0.999 }, "normals face the camera (+z)")
    // Pixel (4, 4) is the first sample: x = (4 - cx) / fx, y = -(4 - cy) / fy (image v grows downwards).
    let first = s.points[0]
    check(near(first.x, (4 - cx) / fx) && near(first.y, -(4 - cy) / fy), "first sample at ((u-cx)/fx, -(v-cy)/fy, -1)")

    // A camera 1 m in front of the wall, looking at it (-z): unprojected samples must land on the wall.
    var t = matrix_identity_float4x4
    t.columns.3 = SIMD4<Float>(centre.x, centre.y, wallZ + 1, 1)
    let onWall = Coverage.depthSamples(depth: flat, width: w, height: h, fx: fx, fy: fy, cx: cx, cy: cy, cameraToWorld: t)
    check(onWall.points.allSatisfy { near($0.z, wallZ) }, "with a camera transform the samples land on the wall")
    let c = Coverage()
    c.add(points: onWall.points, normals: onWall.normals, camera: centre + normal, sharp: true)
    check(c.level(at: centre) == .good, "depth samples from 1 m make the wall centre good")

    // A camera turned 90 degrees about y (looking along -x): the normals turn with it.
    let r = simd_float4x4(simd_quatf(angle: Float.pi / 2, axis: SIMD3<Float>(0, 1, 0)))
    let turned = Coverage.depthSamples(depth: flat, width: w, height: h, fx: fx, fy: fy, cx: cx, cy: cy, cameraToWorld: r)
    check(turned.normals.allSatisfy { simd_dot($0, SIMD3<Float>(1, 0, 0)) > 0.999 }, "rotated camera: normals rotate to +x")

    // Depth edge: left half at 1 m, right half at 3 m. Samples next to the edge are skipped; invalid depth too.
    var step = flat
    for j in 0..<h { for i in (w / 2)..<w { step[j * w + i] = 3.0 } }
    for i in 0..<w { step[96 * w + i] = 0 }   // one row with no depth
    let e = Coverage.depthSamples(depth: step, width: w, height: h, fx: fx, fy: fy, cx: cx, cy: cy, cameraToWorld: ident)
    let nearEdge = e.points.filter { p in
        let u = p.x / -p.z * fx + cx
        return abs(u - 126) < 3   // the samples at u = 124 and 128 straddle the edge (between 127 and 128)
    }
    check(nearEdge.isEmpty, "no samples whose neighbours straddle the depth edge")
    check(e.points.count < expected, "edge and missing depth remove samples (\(e.points.count) of \(expected))")
    check(e.points.allSatisfy { near($0.z, -1) || near($0.z, -3) }, "remaining samples are on one side or the other")

    // Float16-style input works through the generic (Double here, as Float16 is not on every Mac).
    let dbl = [Double](repeating: 2.0, count: w * h)
    let d = Coverage.depthSamples(depth: dbl, width: w, height: h, fx: fx, fy: fy, cx: cx, cy: cy, cameraToWorld: ident)
    check(d.points.count == expected && d.points.allSatisfy { near($0.z, -2) }, "generic depth type works")
}

print("Speed")
do {
    let w = 256, h = 192
    var depth = [Float](repeating: 0, count: w * h)
    for j in 0..<h { for i in 0..<w { depth[j * w + i] = 1.5 + 0.004 * Float(i) } }
    let c = Coverage()
    var totalPoints = 0
    let start = DispatchTime.now().uptimeNanoseconds
    for k in 0..<200 {
        var t = matrix_identity_float4x4
        t.columns.3 = SIMD4<Float>(Float(k) * 0.05, 0, 0, 1)
        let s = Coverage.depthSamples(depth: depth, width: w, height: h, fx: 200, fy: 200, cx: 128, cy: 96, cameraToWorld: t)
        c.add(points: s.points, normals: s.normals, camera: SIMD3<Float>(Float(k) * 0.05, 0, 0), sharp: k % 3 != 0)
        totalPoints += s.points.count
    }
    let ns = DispatchTime.now().uptimeNanoseconds - start
    let msPerThousand = Double(ns) / 1e6 / (Double(totalPoints) / 1000)
    print("  \(totalPoints) points in \(Double(ns) / 1e6) ms: \(String(format: "%.3f", msPerThousand)) ms per 1000 points (sample + add), \(c.cellCount) cells")
    check(msPerThousand < 1.0, "under 1 ms per 1000 points")
    let verts = (0..<100_000).map { i in SIMD3<Float>(Float(i % 100) * 0.03, Float(i / 100 % 100) * 0.03, -1.5) }
    let s0 = DispatchTime.now().uptimeNanoseconds
    let sum = c.summary(over: verts)
    let summaryMs = Double(DispatchTime.now().uptimeNanoseconds - s0) / 1e6
    print("  summary over 100 000 vertices: \(String(format: "%.1f", summaryMs)) ms (\(sum.good) good, \(sum.weak) weak, \(sum.none) none)")
    check(sum.good + sum.weak + sum.none == verts.count, "summary over 100 000 vertices adds up")
}

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All coverage checks passed")
