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

// MARK: Deleting a stop

print("Deleting a stop")
do {
    // Stops with ids 3, 7, 9 (not 0, 1, 2: ids are folder names and must not be renumbered), walked around a corner.
    let a = p(0, 0, 0), b = p(3, 0, 0), c = p(3, 0, -3)
    let ab = TourGraph.Leg(from: 3, to: 7, points: walk([a, p(1.5, 0, 0.3), b]))
    let bc = TourGraph.Leg(from: 7, to: 9, points: walk([b, p(3.3, 0, -1.5), c]))
    let all = [ab, bc]

    let middle = TourGraph.removeStop(7, legs: all)
    check(middle.count == 1, "delete middle of three: one leg left")
    if let leg = middle.first {
        check(leg.from == 3 && leg.to == 9, "joined leg goes from the first stop to the last (ids 3 -> 9)")
        check(leg.points.count == ab.points.count + bc.points.count - 1, "joined leg keeps every walked point once")
        check(simd_distance(leg.points[0], a) < 1e-6 && simd_distance(leg.points[leg.points.count - 1], c) < 1e-6,
              "joined leg starts at the first stop and ends at the last")
        check(leg.points.contains { simd_distance($0, b) < 1e-6 }, "joined leg still passes through where the deleted stop was")
        // Links after deletion: stops are now [a, c] at indices 0, 1.
        let asIndex = TourGraph.Leg(from: 0, to: 1, points: leg.points)
        check(links(0, [a, c], [asIndex]) == [1] && links(1, [a, c], [asIndex]) == [0], "links after deletion connect the two neighbours")
    }

    let first = TourGraph.removeStop(3, legs: all)
    check(first.count == 1 && first[0].from == 7 && first[0].to == 9, "delete first: its leg is dropped, the other kept")
    check(first.first?.points.count == bc.points.count, "the kept leg is unchanged")
    let last = TourGraph.removeStop(9, legs: all)
    check(last.count == 1 && last[0].from == 3 && last[0].to == 7, "delete last: its leg is dropped, the other kept")
    check(TourGraph.removeStop(42, legs: all).count == 2, "deleting a stop with no legs changes nothing")

    // A longer chain 0 -> 1 -> 2 -> 3 -> 4 (ids 10..14); delete 12, then 13: the chain stays whole and in order.
    var chain: [TourGraph.Leg] = []
    for k in 0..<4 {
        chain.append(TourGraph.Leg(from: 10 + k, to: 11 + k, points: walk([p(Float(k), 0, 0), p(Float(k + 1), 0, 0)])))
    }
    let once = TourGraph.removeStop(12, legs: chain)
    check(once.map { "\($0.from)-\($0.to)" } == ["10-11", "11-13", "13-14"], "chain: 12 removed, 11 joined to 13 in place")
    let twice = TourGraph.removeStop(13, legs: once)
    check(twice.map { "\($0.from)-\($0.to)" } == ["10-11", "11-14"], "chain: then 13 removed, 11 joined to 14")
    if twice.count == 2 {
        let pts = twice[1].points
        var ordered = true
        for k in 1..<pts.count where pts[k].x < pts[k - 1].x - 1e-6 { ordered = false }
        check(ordered && abs(pts[0].x - 1) < 1e-6 && abs(pts[pts.count - 1].x - 4) < 1e-6, "joined points run from 11 to 14 in walking order")
        let stops = [p(0, 0, 0), p(1, 0, 0), p(4, 0, 0)]
        let indexed = [TourGraph.Leg(from: 0, to: 1, points: twice[0].points), TourGraph.Leg(from: 1, to: 2, points: pts)]
        check(links(1, stops, indexed) == [0, 2], "middle stop still links both ways")
    }
}

// MARK: Heading of a retaken stop

print("Retake heading")
do {
    /// The heading at which the viewer shows a panorama direction: turn it as SceneKit's eulerAngles.y does.
    func viewerHeading(_ panoramaHeading: Float, rotation: Float) -> Float {
        let d = SIMD3<Float>(sin(panoramaHeading), 0, -cos(panoramaHeading))
        let turned: SIMD3<Float> = simd_quatf(angle: rotation, axis: SIMD3<Float>(0, 1, 0)).act(d)
        return atan2(turned.x, -turned.z)
    }
    func close(_ a: Float, _ b: Float) -> Bool { abs(TourGraph.wrap(a - b)) < 1e-4 }

    var model = true
    var retake = true
    var seed: UInt64 = 777
    func rand() -> Float {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Float(seed >> 40) / Float(1 << 24) * 2 * Float.pi - Float.pi
    }
    for _ in 0..<500 {
        let h = rand(), old = rand(), faced = rand()
        if !close(TourGraph.tourHeading(panoramaHeading: h, rotation: old), viewerHeading(h, rotation: old)) { model = false }
        // The old panorama's middle (heading 0) and the new one's start direction land on the same tour heading.
        let new = TourGraph.retakeRotation(oldRotation: old, faced: faced)
        let oldMiddle = viewerHeading(0, rotation: old)
        if !close(viewerHeading(faced, rotation: new), oldMiddle) { retake = false }
    }
    check(model, "tourHeading matches how the viewer turns the sphere")
    check(retake, "retaken stop: the direction faced at start lands where the old middle was")
    // How finish() reads rotation from an anchor ARKit turned by phi: atan2(-m.columns.0.z, m.columns.0.x) == phi.
    let phi: Float = 0.4
    let m = simd_float4x4(simd_quatf(angle: phi, axis: SIMD3<Float>(0, 1, 0)))
    check(close(atan2(-m.columns.0.z, m.columns.0.x), phi), "rotation stored at finish is the anchor's turn about y")
    check(close(TourGraph.wrap(3 * Float.pi), Float.pi) && abs(TourGraph.wrap(-7)) <= Float.pi, "angles wrap into -pi...pi")
}

// MARK: Floors (B4)

print("Floors")
do {
    check(TourGraph.floors(heights: []).isEmpty, "no stops: no floors")
    check(TourGraph.floors(heights: [1.4]) == [0], "one stop: floor 0")
    // One storey: heights wander (phone held higher or lower, a step or two) but never jump 1.8 m.
    let one: [Float] = [1.40, 1.55, 1.20, 1.62, 2.9, 1.45]
    check(TourGraph.floors(heights: one) == [0, 0, 0, 0, 0, 0], "a single storey (gaps under 1.8 m) is all floor 0")
    check(TourGraph.floorCount(TourGraph.floors(heights: one)) == 1, "single storey: one floor")
    // Two storeys about 3 m apart, given out of order; floor 0 is the lowest.
    let two: [Float] = [4.5, 1.4, 1.5, 4.4, 1.3, 4.6]
    check(TourGraph.floors(heights: two) == [1, 0, 0, 1, 0, 1], "two storeys: lower is 0, upper is 1, in the given order")
    check(TourGraph.floorCount(TourGraph.floors(heights: two)) == 2, "two storeys: two floors")
    // A basement below the ground floor, and a top floor.
    let three: [Float] = [1.4, -1.6, 4.5, 1.5, -1.5]
    check(TourGraph.floors(heights: three) == [1, 0, 2, 1, 0], "basement 0, ground 1, upper 2")
    check(TourGraph.floors(heights: [0, 1.8]) == [0, 0], "a gap of exactly 1.8 m does not start a floor")
    check(TourGraph.floors(heights: [0, 1.81]) == [0, 1], "a gap just over 1.8 m does")
    // A stop on a landing half way up joins the floors (documented limit).
    check(TourGraph.floors(heights: [1.4, 3.0, 4.5]) == [0, 0, 0], "a stop on a landing half way keeps one floor")
    // Floor of a height: nearest stop in height.
    let f = TourGraph.floors(heights: two)
    check(TourGraph.floor(ofHeight: 1.6, heights: two, floors: f) == 0, "phone at 1.6 m is on the lower floor")
    check(TourGraph.floor(ofHeight: 3.2, heights: two, floors: f) == 1, "phone at 3.2 m (up the stairs) is on the upper floor")
    check(TourGraph.floor(ofHeight: 2.0, heights: [], floors: []) == 0, "no stops: floor 0")
    // How legs are drawn.
    check(TourGraph.legLook(fromFloor: 0, toFloor: 0, shown: 0) == .plain, "leg on the shown floor: plain")
    check(TourGraph.legLook(fromFloor: 1, toFloor: 1, shown: 0) == .otherFloor, "leg on another floor: not on this map")
    check(TourGraph.legLook(fromFloor: 0, toFloor: 1, shown: 0) == .stairs(markAtEnd: true), "stairs up from here: mark at its far end")
    check(TourGraph.legLook(fromFloor: 0, toFloor: 1, shown: 1) == .stairs(markAtEnd: false), "the same stairs from upstairs: mark at its start")
}

// MARK: Adding stops: session -> tour alignment (B5)

print("Adding stops to a tour")
do {
    func close(_ a: Float, _ b: Float) -> Bool { abs(TourGraph.wrap(a - b)) < 1e-4 }
    func near(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool { simd_distance(a, b) < 1e-3 }
    /// The heading at which the viewer shows a panorama direction (SceneKit turn by eulerAngles.y = rotation).
    func viewerHeading(_ panoramaHeading: Float, rotation: Float) -> Float {
        let d = SIMD3<Float>(sin(panoramaHeading), 0, -cos(panoramaHeading))
        let turned: SIMD3<Float> = simd_quatf(angle: rotation, axis: SIMD3<Float>(0, 1, 0)).act(d)
        return atan2(turned.x, -turned.z)
    }
    func heading(_ d: SIMD3<Float>) -> Float { atan2(d.x, -d.z) }

    var seed: UInt64 = 4242
    func rand(_ lo: Float, _ hi: Float) -> Float {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return lo + Float(seed >> 40) / Float(1 << 24) * (hi - lo)
    }
    var pointsOK = true, headingsOK = true, panoramaOK = true, anchorOK = true, roundTrip = true, phoneHeight = true
    for _ in 0..<300 {
        // The new session relates to the tour by an unknown turn g and offset u (written independently, with a
        // quaternion): session = Rg * tour + u.
        let g = rand(-Float.pi, Float.pi)
        let u = SIMD3<Float>(rand(-20, 20), rand(-2, 2), rand(-20, 20))
        let rg = simd_quatf(angle: g, axis: SIMD3<Float>(0, 1, 0))
        func toSession(_ p: SIMD3<Float>) -> SIMD3<Float> { rg.act(p) + u }
        // Existing stop K: where its phone was, and its rotation (its panorama middle is at tour heading -r).
        let stopP = SIMD3<Float>(rand(-10, 10), rand(-1, 5), rand(-10, 10))
        let r = rand(-Float.pi, Float.pi)
        let middleDir = SIMD3<Float>(sin(-r), 0, -cos(-r))                 // tour direction of K's panorama middle
        // The person stands on K with the phone where it was and faces the middle: the session sees this.
        let phone = toSession(stopP)
        let faced = heading(rg.act(middleDir))
        let a = TourGraph.alignment(stopPosition: stopP, stopRotation: r, phonePosition: phone, faced: faced)
        if !near(a.apply(phone), stopP) { phoneHeight = false }
        // Any point captured in the session maps back to where it is in the tour.
        let q = SIMD3<Float>(rand(-15, 15), rand(-3, 6), rand(-15, 15))
        if !near(a.apply(toSession(q)), q) { pointsOK = false }
        if !near(a.inverse().apply(q), toSession(q)) { roundTrip = false }
        // Any direction's heading too.
        let dirT = SIMD3<Float>(rand(-1, 1), 0, rand(-1, 1))
        if simd_length(dirT) > 0.1 {
            let hs = heading(rg.act(dirT))
            if !close(a.tourHeading(sessionHeading: hs), heading(dirT)) { headingsOK = false }
        }
        // A stop taken in the session: its panorama's column at longitude L shows session heading L. Drawn with the
        // rotation given, it must land at the tour heading of the same physical direction.
        let rotation = a.tourRotation(sessionRotation: 0)
        let longitude = rand(-Float.pi, Float.pi)
        let sessionDir = SIMD3<Float>(sin(longitude), 0, -cos(longitude))
        let tourDir: SIMD3<Float> = rg.inverse.act(sessionDir)
        if !close(viewerHeading(longitude, rotation: rotation), heading(tourDir)) { panoramaOK = false }
        // With an ARKit correction: the anchor turned by phi means session heading L is at corrected heading L - phi.
        let phi = rand(-0.2, 0.2)
        let corrected = a.tourRotation(sessionRotation: phi)
        let correctedTour = heading(tourDir) - phi
        if !close(viewerHeading(longitude, rotation: corrected), correctedTour) { anchorOK = false }
    }
    check(phoneHeight, "the phone at \"I'm here\" maps onto the stop's stored position, height included")
    check(pointsOK, "300 rotated + moved sessions: session points map back to their tour coordinates")
    check(roundTrip, "inverse() takes tour coordinates back to the session's")
    check(headingsOK, "session headings map to tour headings")
    check(panoramaOK, "a stop taken in the session gets a rotation that lines its panorama up with the tour")
    check(anchorOK, "with ARKit's anchor turn phi the rotation still agrees (phi + yaw)")

    // Identity: a session that already uses the tour's coordinates (relocalised) aligns to identity.
    let p0 = SIMD3<Float>(2, 1.4, -3)
    let r0: Float = 0.7
    let same = TourGraph.alignment(stopPosition: p0, stopRotation: r0, phonePosition: p0, faced: -r0)
    check(abs(same.yaw) < 1e-6 && simd_length(same.shift) < 1e-5, "standing on a stop in the tour's own coordinates gives identity")
    let id = TourGraph.Alignment.identity
    let x = SIMD3<Float>(1.25, -0.5, 7.75)
    check(id.apply(x) == x, "identity leaves points exactly as they are")
    check(id.tourRotation(sessionRotation: 0.3) == 0.3 && id.tourHeading(sessionHeading: -1.2) == -1.2, "identity leaves headings and rotations")
    let b = TourGraph.Alignment(yaw: 1.1, shift: SIMD3<Float>(3, 0.2, -4))
    check(near(b.then(id).apply(x), b.apply(x)) && near(id.then(b).apply(x), b.apply(x)), "composing with identity changes nothing")
    let c = TourGraph.Alignment(yaw: -2.5, shift: SIMD3<Float>(-1, 0, 2))
    check(near(b.then(c).apply(x), c.apply(b.apply(x))), "then() applies the first, then the second")
    let loop = b.then(b.inverse())
    check(abs(loop.yaw) < 1e-5 && simd_length(loop.shift) < 1e-4, "an alignment followed by its inverse is identity")
}

print("First new leg and new stop ids")
do {
    let stops = [p(0, 1.4, 0), p(4, 1.4, 0), p(4, 4.4, 0)]
    // Starts on stop 0, walks past stop 1 (0.5 m off) and on.
    let path = walk([p(0, 1.4, 0), p(4, 1.4, 0.5), p(8, 1.4, 0.5)])
    let passed = TourGraph.lastStopPassed(path: path, stops: stops)
    check(passed?.stop == 1, "the leg starts from the last existing stop walked past")
    if let passed { check(simd_distance(path[passed.at], stops[1]) <= 1.0, "at the path point next to it") }
    let fromStart = TourGraph.lastStopPassed(path: walk([p(0, 1.4, 0), p(0, 1.4, 6)]), stops: stops)
    check(fromStart?.stop == 0 && (fromStart?.at ?? -1) >= 3 && (fromStart?.at ?? 99) <= 4,
          "walked straight away from \"I'm here\": starts from that stop, about 1 m along")
    check(TourGraph.lastStopPassed(path: walk([p(10, 1.4, 10), p(12, 1.4, 10)]), stops: stops) == nil, "a path that passes no stop: no leg")
    check(TourGraph.lastStopPassed(path: [p(4, 1.4, 0.2)], stops: [p(4, 4.4, 0)]) == nil, "a stop on another floor above the path does not count")
    check(TourGraph.nextStopID(ids: [0, 1, 2, 5], folderNames: ["00", "01", "02", "05", "06", "05-retake", ".DS_Store"]) == 7,
          "next id follows the highest id or folder (a folder left on disk is never reused)")
    check(TourGraph.nextStopID(ids: [], folderNames: []) == 0, "an empty tour starts at 0")
}

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All tour link checks passed")
