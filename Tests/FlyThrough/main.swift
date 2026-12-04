// Checks the fly-through video maths (App/Sources/Export/FlyThroughPath.swift). Built and run by CI:
//   swiftc -O App/Sources/Panorama/TourGraph.swift App/Sources/Export/FlyThroughPath.swift Tests/FlyThrough/main.swift \
//     -o fly-test && ./fly-test

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

func deg(_ d: Float) -> Float { d * Float.pi / 180 }
func yawQuat(_ yaw: Float) -> simd_quatf { simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0)) }
func pose(_ x: Float, _ y: Float, _ z: Float, yaw: Float, fov: Float = 60) -> CameraPose {
    CameraPose(position: SIMD3<Float>(x, y, z), orientation: yawQuat(yaw), fov: fov)
}
/// Heading (TourGraph convention) a camera with this orientation looks along.
func lookHeading(_ q: simd_quatf) -> Float {
    let f: SIMD3<Float> = q.act(SIMD3<Float>(0, 0, -1))
    return atan2(f.x, -f.z)
}
func angleDiff(_ a: Float, _ b: Float) -> Float { abs(TourGraph.wrap(a - b)) }

// MARK: Path through views

print("Fly-through path")
do {
    check(FlyPath([pose(0, 1.5, 0, yaw: 0)], secondsPerSegment: 3) == nil, "fewer than two views: no path")
    check(FlyPath([], secondsPerSegment: 3) == nil, "no views: no path")

    // An L-shaped walk with turns, uneven spacing, one turn on the spot and a change of field of view.
    let poses: [CameraPose] = [
        pose(0, 1.5, 0, yaw: 0),
        pose(0, 1.5, -2, yaw: deg(-30)),
        pose(3, 1.6, -3, yaw: deg(-90), fov: 70),
        pose(3, 1.6, -3, yaw: deg(-180), fov: 70),     // turn on the spot
        pose(3.5, 1.4, -8, yaw: deg(-200)),
    ]
    guard let path = FlyPath(poses, secondsPerSegment: 3) else { fatalError("no path") }
    check(abs(path.duration - 12) < 1e-9, "duration is 3 s per segment on average (12 s for 4 segments): \(path.duration)")
    check(path.times.count == poses.count && path.times[0] == 0, "one time per view, starting at 0")
    var increasing = true
    for k in 1..<path.times.count where !(path.times[k] > path.times[k - 1]) { increasing = false }
    check(increasing, "every segment takes some time (the turn on the spot too)")

    // Passes through every view at its time.
    var worstPosition: Float = 0
    var worstAngle: Float = 0
    var worstFov: Float = 0
    for (k, key) in poses.enumerated() {
        let s = path.sample(at: path.times[k])
        worstPosition = max(worstPosition, simd_distance(s.position, key.position))
        worstAngle = max(worstAngle, FlyPath.angleBetween(s.orientation, key.orientation))
        worstFov = max(worstFov, abs(s.fov - key.fov))
    }
    check(worstPosition < 1e-3, "passes through every view's position at its time (worst \(worstPosition) m)")
    check(worstAngle < 1e-3, "faces every view's direction at its time (worst \(worstAngle) rad)")
    check(worstFov < 1e-3, "has every view's field of view at its time")

    // Speed: continuous where segments meet, zero at both ends, never backing up.
    let h = 0.002
    func speed(_ t: Double) -> Double {
        let a = path.sample(at: t - h).position
        let b = path.sample(at: t + h).position
        return Double(simd_distance(a, b)) / (2 * h)
    }
    func oneSided(_ t: Double, before: Bool) -> Double {
        let e = 0.004
        let t0 = before ? t - 2 * e : t + e
        let t1 = before ? t - e : t + 2 * e
        let a = path.sample(at: t0).position
        let b = path.sample(at: t1).position
        return Double(simd_distance(a, b)) / e
    }
    var joinsOK = true
    var report = ""
    for k in 1..<(poses.count - 1) {
        let before = oneSided(path.times[k], before: true)
        let after = oneSided(path.times[k], before: false)
        // Relative tolerance for the arc-length table and the finite differences, plus a little absolute slack
        // for joins where the camera stops (around the turn on the spot) and is still accelerating nearby.
        let allowed = 0.08 * max(before, after) + 0.03
        report += String(format: " %.3f/%.3f", before, after)
        if abs(before - after) > allowed { joinsOK = false }
    }
    check(joinsOK, "speed has no jump where segments meet (m/s before/after each join:\(report))")
    check(speed(0.004) < 0.05, "starts from rest (ease in): \(speed(0.004)) m/s")
    check(speed(path.duration - 0.004) < 0.05, "comes to rest at the end (ease out)")
    var monotone = true
    var last = -1.0
    var t = 0.0
    while t <= path.duration {
        let d = path.distance(at: t)
        if d < last - 1e-6 { monotone = false }
        last = d
        t += 0.01
    }
    check(monotone, "distance along the path never goes back")
    check(abs(path.distance(at: path.duration) - path.length) < 1e-6, "ends at the full length")

    // A turn on the spot keeps the camera still.
    var still = true
    let a3 = path.times[2], b3 = path.times[3]
    for k in 0...10 {
        let tt = a3 + (b3 - a3) * Double(k) / 10
        if simd_distance(path.sample(at: tt).position, poses[2].position) > 1e-4 { still = false }
    }
    check(still, "a view that only turns keeps the camera in place")

    // Constant speed in the middle of evenly spaced, straight views.
    let line: [CameraPose] = (0..<5).map { pose(Float($0) * 2, 1.5, 0, yaw: deg(-90)) }
    guard let straight = FlyPath(line, secondsPerSegment: 3) else { fatalError("no path") }
    let mid1 = straight.times[1] + 0.5, mid2 = straight.times[2] + 1.5
    let sa = Double(simd_distance(straight.sample(at: mid1 - h).position, straight.sample(at: mid1 + h).position)) / (2 * h)
    let sb = Double(simd_distance(straight.sample(at: mid2 - h).position, straight.sample(at: mid2 + h).position)) / (2 * h)
    check(abs(sa - sb) / sb < 0.03 && abs(sb - 2.0 / 3.0) < 0.03,
          "evenly spaced views: steady speed in the middle (\(sa), \(sb) m/s, expected 0.667)")

    // Short way round: 170° to -170° turns through 180°, not through 0°.
    guard let turn = FlyPath([pose(0, 1.5, 0, yaw: deg(170)), pose(0, 1.5, 0, yaw: deg(-170))], secondsPerSegment: 3) else {
        fatalError("no path")
    }
    var shortWay = true
    for k in 0...20 {
        let s = turn.sample(at: turn.duration * Double(k) / 20)
        let yawNow = -lookHeading(s.orientation)            // yaw = -heading
        if angleDiff(yawNow, Float.pi) > deg(11) { shortWay = false }
    }
    let middle = turn.sample(at: turn.duration / 2)
    check(shortWay && angleDiff(-lookHeading(middle.orientation), Float.pi) < deg(1),
          "orientation takes the short way round (170° to -170° passes 180°)")
    // Same with the stored quaternion's sign flipped (q and -q are the same orientation).
    var flipped = pose(0, 1.5, 0, yaw: deg(-170))
    flipped.orientation = simd_quatf(vector: -flipped.orientation.vector)
    guard let turn2 = FlyPath([pose(0, 1.5, 0, yaw: deg(170)), flipped], secondsPerSegment: 3) else { fatalError("no path") }
    let middle2 = turn2.sample(at: turn2.duration / 2)
    check(angleDiff(-lookHeading(middle2.orientation), Float.pi) < deg(1), "short way also when a quaternion's sign is flipped")
    check(FlyPath.angleBetween(middle2.orientation, middle.orientation) < deg(0.5), "both give the same middle")

    // Clamping outside the path.
    check(simd_distance(path.sample(at: -5).position, poses[0].position) < 1e-4, "before the start: the first view")
    check(simd_distance(path.sample(at: 99).position, poses[4].position) < 1e-4, "after the end: the last view")
}

// MARK: views.json

print("views.json")
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fly-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(FlyViewFile.name)
    check(FlyViewFile.load(url).isEmpty, "missing file: no views")
    try? Data("not json".utf8).write(to: url)
    check(FlyViewFile.load(url).isEmpty, "unreadable file: no views")

    let when = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let views = [FlyView(pose: pose(1, 1.5, 2, yaw: 0.3, fov: 65), added: when),
                 FlyView(pose: pose(-1, 1.2, 0, yaw: -2), added: when)]
    do { try FlyViewFile.save(views, to: url) } catch { check(false, "save failed: \(error)") }
    let back = FlyViewFile.load(url)
    check(back == views, "saved views read back the same, in order")
    if let p = back.first?.pose {
        check(simd_distance(p.position, SIMD3<Float>(1, 1.5, 2)) < 1e-6 && abs(p.fov - 65) < 1e-6, "pose position and fov kept")
        check(FlyPath.angleBetween(p.orientation, yawQuat(0.3)) < 1e-5, "pose orientation kept")
    } else {
        check(false, "first view has a pose")
    }

    let mixed = """
    {"version": 1, "views": [
      {"id": "\(UUID().uuidString)", "position": [0, 1, 2], "orientation": [0, 0, 0, 1]},
      {"id": "not-a-uuid", "position": [0, 1, 2], "orientation": [0, 0, 0, 1]},
      {"id": "\(UUID().uuidString)", "position": [0, 1], "orientation": [0, 0, 0, 1]},
      {"id": "\(UUID().uuidString)", "position": [0, 1, 2], "orientation": [0, 0, 0, 0]},
      {"id": "\(UUID().uuidString)", "position": [3, 1, 2], "orientation": [0, 0.7071, 0, 0.7071], "fov": 70, "future": true}
    ], "somethingNew": 5}
    """
    let tolerant = FlyViewFile.decode(Data(mixed.utf8))
    check(tolerant.count == 2, "bad entries are skipped and the good ones kept (\(tolerant.count) of 5)")
    check(tolerant.first?.pose?.fov == FlyPath.defaultFOV, "no fov stored: the default")
    let bare = "[{\"id\": \"\(UUID().uuidString)\", \"position\": [0, 1, 2], \"orientation\": [0, 0, 0, 1]}]"
    check(FlyViewFile.decode(Data(bare.utf8)).count == 1, "a bare array of views is read too")
    try? FileManager.default.removeItem(at: dir)
}

// MARK: Tour pan plan

print("Tour pan plan")
do {
    // The camera yaw for a heading really looks along that heading.
    var yawOK = true
    for d in stride(from: -170, through: 180, by: 10) {
        let h = deg(Float(d))
        let q = yawQuat(TourPanPlan.cameraYaw(forHeading: h))
        if angleDiff(lookHeading(q), h) > 1e-4 { yawOK = false }
    }
    check(yawOK, "camera yaw for a heading looks along that heading")

    // The sphere turned by `rotation` (eulerAngles.y) carries a panorama direction at session heading L to tour
    // heading L - rotation, which is TourGraph.tourHeading. The plan relies on this.
    var sphereOK = true
    for r in [Float(0), 0.4, -1.3, 2.9] {
        for l in [Float(0), 1, -2, 3] {
            let dir = SIMD3<Float>(sin(l), 0, -cos(l))
            let turned: SIMD3<Float> = yawQuat(r).act(dir)
            let h = TourPanPlan.heading(of: turned)
            if angleDiff(h, TourGraph.tourHeading(panoramaHeading: l, rotation: r)) > 1e-4 { sphereOK = false }
        }
    }
    check(sphereOK, "a sphere turned by rotation shows session heading L at TourGraph.tourHeading(L, rotation)")

    // Stops: east, then north, then back west-ish.
    let stops: [SIMD3<Float>] = [SIMD3(0, 1.4, 0), SIMD3(3, 1.4, 0), SIMD3(3, 1.4, -4), SIMD3(0, 1.4, -4.5)]
    let rotations: [Float] = [0.5, -0.2, 0.1, 0]
    let pans = TourPanPlan.plan(positions: stops, rotations: rotations)
    check(pans.count == 4, "one pan per stop")
    check(angleDiff(pans[0].start, TourGraph.tourHeading(panoramaHeading: 0, rotation: rotations[0])) < 1e-6,
          "first stop starts facing its panorama's middle (tour heading -rotation)")
    check(angleDiff(pans[0].end, deg(90)) < 1e-5, "first stop turns toward the next stop (east = heading 90°)")
    check(angleDiff(pans[1].start, deg(90)) < 1e-5, "second stop starts facing the way it was arrived at")
    check(angleDiff(pans[1].end, 0) < 1e-5, "second stop turns toward the next (north = -z = heading 0)")
    check(abs(pans[1].turn - deg(-90)) < 1e-5, "and turns left 90°, the shorter way")
    var continuous = true
    for k in 0..<(pans.count - 1) where angleDiff(pans[k].end, pans[k + 1].start) > 1e-5 { continuous = false }
    check(continuous, "each stop ends facing the way the next one starts (no jump during the fade)")
    check(abs(pans[3].turn - TourPanPlan.lastStopTurn) < 1e-6, "the last stop turns a quarter to the right")
    var shorter = true
    for p in pans.dropLast() where abs(p.turn) > Float.pi + 1e-5 { shorter = false }
    check(shorter, "no turn is longer than half a circle")

    // Shorter direction across ±180°: arrive heading 170°, next stop at -170°: turn +20°, not -340°.
    let a = SIMD3<Float>(0, 0, 0)
    let b: SIMD3<Float> = a + SIMD3<Float>(sin(deg(170)), 0, -cos(deg(170))) * 3
    let c: SIMD3<Float> = b + SIMD3<Float>(sin(deg(-170)), 0, -cos(deg(-170))) * 3
    let wrapPans = TourPanPlan.plan(positions: [a, b, c], rotations: [0, 0, 0])
    check(abs(wrapPans[1].turn - deg(20)) < 1e-4, "turns 20° across ±180° rather than 340° (turn \(wrapPans[1].turn))")

    // Two stops on the same spot: no direction, keep the heading.
    let same = TourPanPlan.plan(positions: [a, a, b], rotations: [0.3, 0, 0])
    check(angleDiff(same[1].start, same[0].end) < 1e-6, "a stop on the same spot keeps the heading it had")

    // One stop: a full turn starting at its panorama's middle.
    let single = TourPanPlan.plan(positions: [a], rotations: [1.0])
    check(single.count == 1 && abs(single[0].turn - 2 * Float.pi) < 1e-6 && angleDiff(single[0].start, -1.0) < 1e-6,
          "a single stop turns all the way round from its panorama's middle")

    // Timeline: pan 0, fade, pan 1, fade, ...
    let total = TourPanPlan.duration(pans)
    check(abs(total - (4 * 3 + 3 * 1)) < 1e-9, "duration is 3 s per stop plus 1 s per fade")
    let f0 = TourPanPlan.frame(at: 0, pans: pans)
    check(f0.stop == 0 && f0.mix == 0 && angleDiff(f0.heading, pans[0].start) < 1e-6 && f0.zoom == 1, "starts at stop 0's start")
    let fEndPan = TourPanPlan.frame(at: 2.9999, pans: pans)
    check(angleDiff(fEndPan.heading, pans[0].end) < 1e-3, "ends the pan facing the next stop")
    let fFade = TourPanPlan.frame(at: 3.5, pans: pans)
    check(fFade.stop == 0 && abs(fFade.mix - 0.5) < 1e-6 && angleDiff(fFade.heading, pans[0].end) < 1e-6 && fFade.zoom < 1,
          "half way through the fade: half mixed, heading held, pushed in a little")
    let fNext = TourPanPlan.frame(at: 4.0, pans: pans)
    check(fNext.stop == 1 && fNext.mix == 0 && angleDiff(fNext.heading, pans[1].start) < 1e-6
          && abs(fNext.zoom - TourPanPlan.fadeZoom) < 1e-5, "after the fade: next stop, same heading and zoom (no jump)")
    let fBack = TourPanPlan.frame(at: 4.0 + TourPanPlan.zoomBackSeconds + 0.01, pans: pans)
    check(fBack.zoom == 1, "zoom back to normal shortly after")
    let fLast = TourPanPlan.frame(at: total + 5, pans: pans)
    check(fLast.stop == 3 && angleDiff(fLast.heading, pans[3].end) < 1e-6, "after the end: the last stop's last frame")
    var steps = true
    var previous = TourPanPlan.frame(at: 0, pans: pans)
    var tt = 1.0 / 30
    while tt <= total {
        let f = TourPanPlan.frame(at: tt, pans: pans)
        let shown0 = Float(previous.stop) + previous.mix
        let shown1 = Float(f.stop) + f.mix
        if angleDiff(f.heading, previous.heading) > deg(4) || shown1 < shown0 - 1e-6 { steps = false }
        previous = f
        tt += 1.0 / 30
    }
    check(steps, "frame to frame the heading changes smoothly (under 4° a frame) and stops never go back")

    check(FlyVideoTiming.frameCount(seconds: 15) == 450, "15 s at 30 fps is 450 frames")
    check(FlyVideoTiming.frameCount(seconds: 0) == 1, "an empty video still has a frame")
    check(FlyVideoShape.landscape.width == 1920 && FlyVideoShape.portrait.height == 1920, "1080p sizes")
}

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All fly-through checks passed")
