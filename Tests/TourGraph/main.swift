// Checks the tour link rule (App/Sources/Panorama/TourGraph.swift). Built and run by CI:
//   swiftc -O App/Sources/Panorama/TourGraph.swift Tests/TourGraph/main.swift -o tour-graph-test && ./tour-graph-test

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

func p(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> { SIMD3<Float>(x, y, z) }

/// Points every 0.25 m (or closer) along straight lines through the given corners, like the app records.
func walk(_ corners: [SIMD3<Float>]) -> [SIMD3<Float>] {
    guard let first = corners.first else { return [] }
    var out: [SIMD3<Float>] = [first]
    for k in 1..<corners.count {
        let a = corners[k - 1], b = corners[k]
        let n = max(1, Int((simd_distance(a, b) / 0.25).rounded(.up)))
        for s in 1...n { out.append(a + (b - a) * (Float(s) / Float(n))) }
    }
    return out
}

/// Legs between consecutive stops, each walked along the given corners (stop positions included).
func legs(_ routes: [[SIMD3<Float>]]) -> [TourGraph.Leg] {
    var out: [TourGraph.Leg] = []
    for (k, r) in routes.enumerated() { out.append(TourGraph.Leg(from: k, to: k + 1, points: walk(r))) }
    return out
}

func links(_ i: Int, _ stops: [SIMD3<Float>], _ l: [TourGraph.Leg], usable: [Bool]? = nil) -> Set<Int> {
    Set(TourGraph.links(of: i, positions: stops, usable: usable ?? stops.map { _ in true }, legs: l))
}

/// The rule Tour.links(of:) used before paths were recorded, copied verbatim (stitched -> usable).
func oldRule(_ i: Int, _ points: [SIMD3<Float>], _ stitched: [Bool]) -> [Int] {
    guard points.indices.contains(i) else { return [] }
    var out: [Int] = []
    for j in [i - 1, i + 1] where points.indices.contains(j) && stitched[j] { out.append(j) }
    let here = points[i]
    let near = points.indices
        .filter { $0 != i && !out.contains($0) && stitched[$0] }
        .map { j -> (Int, Float) in
            let d = points[j] - here
            return (j, abs(d.y) < 1.2 ? simd_length(SIMD2(d.x, d.z)) : .greatestFiniteMagnitude)
        }
        .filter { $0.1 < 5 }
        .sorted { $0.1 < $1.1 }
        .prefix(3)
    out.append(contentsOf: near.map { $0.0 })
    return out
}

// MARK: L-shaped walk around a corner

print("L-shaped walk around a corner")
do {
    // Along a corridor 3 m, turn left, 3 m on. The ends are 4.24 m apart, through the corner's wall.
    let a = p(0, 0, 0), corner = p(3, 0, 0), b = p(3, 0, -3)
    let stops = [a, corner, b]
    let l = legs([[a, corner], [corner, b]])
    check(simd_length(SIMD2<Float>(b.x - a.x, b.z - a.z)) < 5, "the two ends are under 5 m apart")
    check(links(0, stops, l) == [1], "first stop links only to the corner")
    check(links(1, stops, l) == [0, 2], "corner links to both ends")
    check(links(2, stops, l) == [1], "last stop links only to the corner")
    check(Set(oldRule(0, stops, [true, true, true])) == [1, 2], "(the old rule did link the two ends)")
}

// MARK: Straight corridor

print("Straight corridor")
do {
    let stops = [p(0, 0, 0), p(2, 0, 0), p(4, 0, 0), p(6, 0, 0), p(8, 0, 0)]
    var routes: [[SIMD3<Float>]] = []
    for k in 0..<(stops.count - 1) {
        // Wander up to 0.3 m off the straight line, as people do.
        let mid: SIMD3<Float> = (stops[k] + stops[k + 1]) / 2 + p(0, 0.05, k % 2 == 0 ? 0.3 : -0.3)
        routes.append([stops[k], mid, stops[k + 1]])
    }
    let l = legs(routes)
    check(links(0, stops, l) == [1, 2], "stop at 0 m links to 2 m and 4 m, not 6 m")
    check(links(2, stops, l) == [0, 1, 3, 4], "stop at 4 m links to both neighbours and the stops 4 m either side")
    check(links(4, stops, l) == [2, 3], "stop at 8 m links to 6 m and 4 m")
    // An unstitched stop is left out.
    let usable = [true, true, false, true, true]
    check(links(0, stops, l, usable: usable) == [1], "unstitched stop is not offered")
}

// MARK: A path that misses part of the line

print("Gap in the walked path")
do {
    // Walk from A out 1.5 m sideways around a pillar and back, then on to B. A and C are 4 m apart; the straight
    // line between them passes 1.5 m from the detour.
    let a = p(0, 0, 0), b = p(2, 0, 1.5), c = p(4, 0, 0)
    let stops = [a, b, c]
    let l = legs([[a, p(0, 0, 1.5), b], [b, p(4, 0, 1.5), c]])
    check(links(0, stops, l) == [1], "no link through the pillar")
}

// MARK: Height

print("Height difference")
do {
    // Three stops in a straight line, walked straight. The far one is 1.5 m higher (stairs) or level.
    let a = p(0, 0, 0), m = p(1.5, 0.75, 0), high = p(3, 1.5, 0)
    let l = legs([[a, m], [m, high]])
    check(links(0, [a, m, high], l) == [1], "1.5 m higher: not linked by rule 2")
    let m0 = p(1.5, 0, 0), level = p(3, 0, 0)
    let l0 = legs([[a, m0], [m0, level]])
    check(links(0, [a, m0, level], l0) == [1, 2], "same geometry level: linked")
    // A path walked on the floor above does not open a link below it.
    let upper = TourGraph.Leg(from: 3, to: 4, points: walk([p(0, 3, 0), p(3, 3, 0)]))
    let x = p(0, 0, 0), y = p(3, 0, 0), x2 = p(0, 0, 3), y2 = p(3, 0, 3)
    let around = legs([[x, p(0, 0, 3), x2], [x2, p(3, 0, 3), y2], [y2, p(3, 0, 0), y]])
    let stops = [x, x2, y2, y, p(0, 3, 0), p(3, 3, 0)]
    var all = around
    all.append(TourGraph.Leg(from: 4, to: 5, points: upper.points))
    check(!links(0, stops, all).contains(3), "a path on the floor above does not count")
}

// MARK: Cap

print("At most 3 extra links")
do {
    var stops: [SIMD3<Float>] = []
    for k in 0..<8 { stops.append(p(Float(k), 0, 0)) }
    var routes: [[SIMD3<Float>]] = []
    for k in 0..<7 { routes.append([stops[k], stops[k + 1]]) }
    let l = legs(routes)
    check(links(0, stops, l) == [1, 2, 3, 4], "leg plus the 3 nearest along the corridor")
    check(links(4, stops, l) == Set<Int>([3, 5, 2, 6, 1]), "two legs plus the 3 nearest")
}

// MARK: Old tours

print("Tours without legs keep the old rule")
do {
    var seed: UInt64 = 12345
    func rand() -> Float {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Float(seed >> 40) / Float(1 << 24)
    }
    var same = true
    for _ in 0..<200 {
        let n = 2 + Int(rand() * 12)
        var stops: [SIMD3<Float>] = []
        var stitched: [Bool] = []
        for _ in 0..<n {
            stops.append(p(rand() * 12 - 6, rand() * 3 - 1.5, rand() * 12 - 6))
            stitched.append(rand() > 0.15)
        }
        for i in 0..<n {
            let new = TourGraph.links(of: i, positions: stops, usable: stitched, legs: [])
            if new != oldRule(i, stops, stitched) { same = false }
        }
    }
    check(same, "200 random tours: identical links (same order)")
    check(TourGraph.links(of: 5, positions: [p(0, 0, 0)], usable: [true], legs: []).isEmpty, "out-of-range stop: no links")
}

// MARK: Correcting a leg

print("Moving a leg with its stops")
do {
    let pts = walk([p(0, 0, 0), p(4, 0, 0)])
    let s = p(0.2, 0, 0), e = p(0, 0, -0.4)
    let moved = TourGraph.shift(pts, startShift: s, endShift: e)
    check(moved.count == pts.count, "same number of points")
    check(simd_distance(moved[0], pts[0] + s) < 1e-5, "first point moves with the first stop")
    check(simd_distance(moved[moved.count - 1], pts[pts.count - 1] + e) < 1e-5, "last point moves with the last stop")
    let mid = moved.count / 2
    let expect: SIMD3<Float> = pts[mid] + (s + e) / 2
    check(simd_distance(moved[mid], expect) < 1e-4, "middle point moves half of each")
}

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All tour link checks passed")
