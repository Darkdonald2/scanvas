// Checks the coverage view's pure logic (plan A4). Built and run by CI on a Mac:
//   swiftc -O -wmo App/Sources/Process/Coverage.swift App/Sources/Process/CoverageOverlayLogic.swift \
//     Tests/CoverageOverlay/main.swift -o coverage-overlay-test && ./coverage-overlay-test
//
// 1. Face split: a small wall mesh in an anchor's own space, moved into the world by a transform, is split by
//    the coverage level at each face centroid into a green and an amber part; unphotographed faces are in neither.
// 2. Scheduling: only out-of-date anchors are picked, nearest first, at most the budget, with one slot for an
//    anchor that has waited too long.
// 3. Throttle: a slow average halves the pass rate; a fast one brings it back slowly.

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

// MARK: Face split

print("Face split")

// A 1 m × 0.5 m wall of 10 × 5 squares (two triangles each), in the anchor's x-y plane, facing +z.
let cols = 10, rows = 5
var verts: [SIMD3<Float>] = []
for j in 0...rows {
    for i in 0...cols {
        verts.append(SIMD3<Float>(Float(i) * 0.1, Float(j) * 0.1, 0))
    }
}
var faces: [UInt32] = []
for j in 0..<rows {
    for i in 0..<cols {
        let a = UInt32(j * (cols + 1) + i)
        let b = a + 1
        let c = a + UInt32(cols + 1)
        let d = c + 1
        faces += [a, b, d, a, d, c]
    }
}
let faceCount = faces.count / 3

// The anchor sits 3 m in front of the world origin, shifted 2 m right: world = local + (2, 0, -3).
var transform = matrix_identity_float4x4
transform.columns.3 = SIMD4<Float>(2, 0, -3, 1)

// Fake levels by world x: left third good, middle third weak, right third none. Checks the transform is applied
// (local x is 0...1, world x is 2...3).
func fakeLevels(_ points: [SIMD3<Float>]) -> [Coverage.Level] {
    points.map { p -> Coverage.Level in
        if p.x < 2.0 || p.x > 3.0 || abs(p.z + 3) > 1e-4 { return .none }   // not where the transform puts it
        if p.x < 2.3 { return .good }
        if p.x < 2.6 { return .weak }
        return .none
    }
}
let parts = CoverageOverlayLogic.split(vertices: verts, faces: faces, transform: transform, levels: fakeLevels)
// Columns 0-2 (centroids x 2.03..2.27) good, 3-5 (2.33..2.57) weak, 6-9 none: 3 columns × 5 rows × 2 triangles.
check(parts.good.triangleCount == 30, "30 good triangles (got \(parts.good.triangleCount))")
check(parts.weak.triangleCount == 30, "30 weak triangles (got \(parts.weak.triangleCount))")
check(parts.good.indices.allSatisfy { Int($0) < parts.good.positions.count }, "good indices point into its own vertices")
check(parts.weak.indices.allSatisfy { Int($0) < parts.weak.positions.count }, "weak indices point into its own vertices")
// Good part uses vertex columns 0...3 (4 × 6 = 24 vertices); weak part columns 3...6 (also 24).
check(parts.good.positions.count == 24, "good part keeps only its 24 vertices (got \(parts.good.positions.count))")
check(parts.weak.positions.count == 24, "weak part keeps only its 24 vertices (got \(parts.weak.positions.count))")
// Positions stay in anchor space (the overlay entity carries the anchor's transform).
check(parts.good.positions.allSatisfy { $0.x >= 0 && $0.x <= 0.3001 && $0.z == 0 }, "good positions in anchor space")
check(parts.weak.positions.allSatisfy { $0.x >= 0.2999 && $0.x <= 0.6001 }, "weak positions in anchor space")
// Each part's triangles are the original ones (same corners, same winding).
func triangles(_ p: OverlayPart) -> Set<[Float]> {
    var out = Set<[Float]>()
    for t in 0..<p.triangleCount {
        var key: [Float] = []
        for k in 0..<3 {
            let v = p.positions[Int(p.indices[3 * t + k])]
            key += [v.x, v.y, v.z]
        }
        out.insert(key)
    }
    return out
}
var original = Set<[Float]>()
for t in 0..<faceCount {
    var key: [Float] = []
    for k in 0..<3 {
        let v = verts[Int(faces[3 * t + k])]
        key += [v.x, v.y, v.z]
    }
    original.insert(key)
}
check(triangles(parts.good).isSubset(of: original), "good triangles keep their corners and winding")
check(triangles(parts.weak).isSubset(of: original), "weak triangles keep their corners and winding")
check(triangles(parts.good).isDisjoint(with: triangles(parts.weak)), "no triangle is in both parts")

// Bad index: skipped, not a crash.
let broken = CoverageOverlayLogic.split(vertices: verts, faces: [0, 1, 9999] + faces, transform: transform, levels: fakeLevels)
check(broken.good.triangleCount == 30, "a triangle with an out-of-range index is skipped")
let empty = CoverageOverlayLogic.split(vertices: [], faces: [], transform: transform, levels: fakeLevels)
check(empty.good.isEmpty && empty.weak.isEmpty, "empty mesh gives empty parts")

// With the real coverage model: photograph the wall's left half head-on from 1 m (good) and leave the rest.
print("Face split with a Coverage model")
let coverage = Coverage()
var seen: [SIMD3<Float>] = []
var y: Float = 0.005
while y < 0.5 {
    var x: Float = 2.005
    while x < 2.45 {
        seen.append(SIMD3<Float>(x, y, -3))
        x += 0.01
    }
    y += 0.01
}
let towards = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, 1), count: seen.count)
coverage.add(points: seen, normals: towards, camera: SIMD3<Float>(2.2, 0.25, -2), sharp: true)
let real = CoverageOverlayLogic.split(vertices: verts, faces: faces, transform: transform, coverage: coverage)
check(real.good.triangleCount > 0, "photographed faces are good (\(real.good.triangleCount))")
check(real.weak.triangleCount == 0, "nothing weak")
let unseen = faceCount - real.good.triangleCount
check(unseen > 0, "unphotographed faces get no overlay (\(unseen))")
// Every good triangle's centroid is in the photographed half (with the one-cell neighbour fallback: x < 2.6).
var goodInside = true
for t in 0..<real.good.triangleCount {
    var sum = SIMD3<Float>(0, 0, 0)
    for k in 0..<3 { sum += real.good.positions[Int(real.good.indices[3 * t + k])] }
    let cx: Float = sum.x / 3 + 2
    if cx > 2.6 { goodInside = false }
}
check(goodInside, "good faces are only where the photo looked")
let levelsOne = coverage.levels(at: [SIMD3<Float>(2.2, 0.2, -3), SIMD3<Float>(2.95, 0.2, -3)])
check(levelsOne == [.good, .none], "Coverage.levels(at:) matches level(at:)")

// MARK: Scheduling

print("Scheduling")
typealias C = OverlayCandidate<Int>
func cand(_ id: Int, _ d: Float, stamp: Int = 1, built: Int? = 1, version: Int? = 5,
          firstSeen: TimeInterval = 0, lastBuilt: TimeInterval? = 9) -> C {
    C(id: id, distance: d, geometryStamp: stamp, builtStamp: built, builtVersion: version,
      firstSeen: firstSeen, lastBuilt: lastBuilt)
}
let now: TimeInterval = 10
// Up to date: nothing to do.
check(CoverageOverlayLogic.pick([cand(1, 1), cand(2, 2)], version: 5, now: now).isEmpty, "nothing picked when all up to date")
// Geometry changed on 2, never built 3, coverage changed for none.
let mixed = [cand(1, 1), cand(2, 4, stamp: 2), cand(3, 2, built: nil, version: nil, firstSeen: 9.5, lastBuilt: nil)]
check(CoverageOverlayLogic.pick(mixed, version: 5, now: now) == [3, 2], "only changed or new anchors, nearest first")
// Coverage version changed: all stale; nearest three of five.
let five = [cand(1, 5), cand(2, 1), cand(3, 4), cand(4, 2), cand(5, 3)]
check(CoverageOverlayLogic.pick(five, version: 6, now: now) == [2, 4, 5], "coverage change: nearest three (budget 3)")
check(CoverageOverlayLogic.pick(five, version: 6, now: now, budget: 1) == [2], "budget 1: nearest only")
check(CoverageOverlayLogic.pick(five, version: 6, now: now, budget: 0).isEmpty, "budget 0: none")
// Anchor 9 is far but has waited 5 s: it takes one slot, the rest go to the nearest.
let starving = five + [cand(9, 20, lastBuilt: 5)]
check(CoverageOverlayLogic.pick(starving, version: 6, now: now) == [9, 2, 4], "a long-waiting anchor gets one slot")
// A never-built far anchor seen 4 s ago also counts as waiting.
let newFar = five + [cand(8, 30, built: nil, version: nil, firstSeen: 6, lastBuilt: nil)]
check(CoverageOverlayLogic.pick(newFar, version: 6, now: now) == [8, 2, 4], "a never-built anchor waiting 4 s gets one slot")
// Waiting anchors that are up to date are not picked.
let fresh = [cand(1, 1, lastBuilt: 0)]
check(CoverageOverlayLogic.pick(fresh, version: 5, now: now).isEmpty, "an old but up-to-date anchor is left alone")
check(CoverageOverlayLogic.needsRebuild(cand(1, 1), version: 5) == false, "needsRebuild false when current")
check(CoverageOverlayLogic.needsRebuild(cand(1, 1, stamp: 3), version: 5), "needsRebuild true when geometry changed")
check(CoverageOverlayLogic.needsRebuild(cand(1, 1), version: 7), "needsRebuild true when coverage changed")

// MARK: Throttle

print("Throttle")
var throttle = OverlayThrottle()
check(throttle.passesPerSecond == 4, "starts at 4 passes a second")
var t: TimeInterval = 100
var change: OverlayThrottle.Change?
// 20 ms passes for over 2 s: halve once at the end of the window.
for _ in 0..<9 {
    change = throttle.record(0.020, at: t)
    t += 0.25
}
check(throttle.passesPerSecond == 2, "slow passes halve the rate (now \(throttle.passesPerSecond))")
var reportedSlow = false
if case .some(.slowed) = change { reportedSlow = true }
check(reportedSlow, "the slowdown is reported (for the log line)")
check(throttle.slowdowns == 1, "one slowdown counted")
// Keep being slow: 2 → 1 → 0.5 → stays at 0.5.
for _ in 0..<40 {
    _ = throttle.record(0.030, at: t)
    t += 0.5
}
check(throttle.passesPerSecond == CoverageOverlayLimits.minPassesPerSecond, "never below the minimum rate")
// Fast passes: back up by 1.25× per window, never above 4.
let before = throttle.passesPerSecond
var sawRestore = false
for _ in 0..<20 {
    if case .some(.restored) = throttle.record(0.002, at: t) { sawRestore = true }
    t += 0.6
}
check(sawRestore && throttle.passesPerSecond > before, "fast passes raise the rate again")
check(throttle.passesPerSecond < 4, "but slowly (now \(throttle.passesPerSecond))")
for _ in 0..<400 {
    _ = throttle.record(0.002, at: t)
    t += 0.5
}
check(throttle.passesPerSecond == CoverageOverlayLimits.maxPassesPerSecond, "never above the maximum rate")
// In between the two thresholds: no change.
let steady = throttle.passesPerSecond
for _ in 0..<20 {
    _ = throttle.record(0.009, at: t)
    t += 0.25
}
check(throttle.passesPerSecond == steady, "8-12 ms passes leave the rate alone")
// Average, not single spikes: one 40 ms pass among fast ones does not slow it.
var spiky = OverlayThrottle()
var ts: TimeInterval = 0
for i in 0..<10 {
    _ = spiky.record(i == 3 ? 0.040 : 0.004, at: ts)
    ts += 0.25
}
check(spiky.passesPerSecond == 4, "one slow pass in a fast window does not throttle")

print(failures == 0 ? "All coverage overlay checks passed." : "\(failures) coverage overlay check(s) FAILED.")
exit(failures == 0 ? 0 : 1)
