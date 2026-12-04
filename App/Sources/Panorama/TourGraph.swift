import Foundation
import simd

// Which tour stops the viewer can step between. Pure logic (Foundation + simd only), so it can be checked on
// its own by Tests/TourGraph/main.swift:
//   swiftc -O App/Sources/Panorama/TourGraph.swift Tests/TourGraph/main.swift -o tour-graph-test && ./tour-graph-test
//
// Rules:
// 1. Two stops joined by a recorded leg (the path walked from one to the next while capturing) are always linked.
// 2. Two other stops are linked only if they are within `maxDistance` across, less than `maxRise` apart in
//    height, and the straight line between them, sampled every `step`, stays within `corridor` (across) of
//    some recorded path point all the way. That keeps a link from going through a wall the user walked around.
//    At most `maxNearby` such links per stop, nearest first.
// 3. A tour with no legs (made before paths were recorded) keeps the old rule: the stops taken just before and
//    after, plus the nearest `maxNearby` others within `maxDistance` and `maxRise`.

enum TourGraph {
    /// A walked stretch between two stops. `from` and `to` are indices into the stop list; points are in
    /// metres on ARKit's axes (y up), in walking order.
    struct Leg {
        var from: Int
        var to: Int
        var points: [SIMD3<Float>]

        init(from: Int, to: Int, points: [SIMD3<Float>]) {
            self.from = from
            self.to = to
            self.points = points
        }
    }

    static let maxDistance: Float = 5
    static let maxRise: Float = 1.2
    static let corridor: Float = 0.6
    static let step: Float = 0.25
    static let maxNearby = 3

    /// The stops linked to stop `i`. `usable[j]` false (for example not stitched yet) keeps stop j out of the
    /// list; a missing entry counts as usable.
    static func links(of i: Int, positions: [SIMD3<Float>], usable: [Bool], legs: [Leg]) -> [Int] {
        guard positions.indices.contains(i) else { return [] }
        var out: [Int] = []
        if legs.isEmpty {
            // Rule 3: the old rule, unchanged.
            for j in [i - 1, i + 1] where positions.indices.contains(j) && isUsable(j, usable) { out.append(j) }
            let near = nearby(i, positions: positions, usable: usable, excluding: out)
            out.append(contentsOf: near.prefix(maxNearby))
            return out
        }
        // Rule 1: walked legs.
        for leg in legs {
            var j = -1
            if leg.from == i {
                j = leg.to
            } else if leg.to == i {
                j = leg.from
            }
            guard j != i, positions.indices.contains(j), isUsable(j, usable), !out.contains(j) else { continue }
            out.append(j)
        }
        // Rule 2: close stops with a walked path all along the straight line between them.
        var path: [SIMD3<Float>] = []
        for leg in legs { path.append(contentsOf: leg.points) }
        var added = 0
        for j in nearby(i, positions: positions, usable: usable, excluding: out) {
            if added >= maxNearby { break }
            if followsPath(from: positions[i], to: positions[j], path: path) {
                out.append(j)
                added += 1
            }
        }
        return out
    }

    private static func isUsable(_ j: Int, _ usable: [Bool]) -> Bool {
        usable.indices.contains(j) ? usable[j] : true
    }

    /// Other usable stops within `maxDistance` across and `maxRise` in height, nearest first.
    static func nearby(_ i: Int, positions: [SIMD3<Float>], usable: [Bool], excluding: [Int]) -> [Int] {
        let here = positions[i]
        var found: [(index: Int, distance: Float)] = []
        for j in positions.indices where j != i && !excluding.contains(j) && isUsable(j, usable) {
            let d: SIMD3<Float> = positions[j] - here
            guard abs(d.y) < maxRise else { continue }
            let across = simd_length(SIMD2<Float>(d.x, d.z))
            if across < maxDistance { found.append((j, across)) }
        }
        found.sort { a, b in a.distance != b.distance ? a.distance < b.distance : a.index < b.index }
        return found.map { $0.index }
    }

    /// True when every point of the straight line a→b, sampled every `step`, has a path point within
    /// `corridor` across (and within `maxRise` in height, so a path on another floor does not count).
    static func followsPath(from a: SIMD3<Float>, to b: SIMD3<Float>, path: [SIMD3<Float>]) -> Bool {
        // Only path points near the line can matter.
        let margin = SIMD3<Float>(corridor, maxRise, corridor)
        let lo: SIMD3<Float> = simd_min(a, b) - margin
        let hi: SIMD3<Float> = simd_max(a, b) + margin
        var near: [SIMD3<Float>] = []
        for p in path where p.x >= lo.x && p.x <= hi.x && p.y >= lo.y && p.y <= hi.y && p.z >= lo.z && p.z <= hi.z {
            near.append(p)
        }
        guard !near.isEmpty else { return false }
        let d: SIMD3<Float> = b - a
        let length = simd_length(SIMD2<Float>(d.x, d.z))
        let n = max(1, Int((length / step).rounded(.up)))
        let limit = corridor * corridor
        for k in 0...n {
            let t = Float(k) / Float(n)
            let s: SIMD3<Float> = a + d * t
            var covered = false
            for p in near {
                if abs(p.y - s.y) >= maxRise { continue }
                let dx = p.x - s.x
                let dz = p.z - s.z
                if dx * dx + dz * dz <= limit {
                    covered = true
                    break
                }
            }
            if !covered { return false }
        }
        return true
    }

    /// Moves a leg recorded in the session's raw coordinates along with its two stops, after ARKit corrected
    /// the stops' positions: the first point moves by `startShift`, the last by `endShift`, and the points in
    /// between by a blend of the two in proportion to the distance walked. Rotation of the correction is not
    /// applied, and drift in the middle of a long leg is not removed.
    static func shift(_ points: [SIMD3<Float>], startShift: SIMD3<Float>, endShift: SIMD3<Float>) -> [SIMD3<Float>] {
        guard points.count > 1 else { return points.map { $0 + startShift } }
        var walked: [Float] = [0]
        for k in 1..<points.count {
            let step = simd_distance(points[k], points[k - 1])
            walked.append(walked[k - 1] + step)
        }
        let total = walked[walked.count - 1]
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(points.count)
        for k in points.indices {
            let t: Float = total > 0 ? walked[k] / total : Float(k) / Float(points.count - 1)
            let move: SIMD3<Float> = startShift + (endShift - startShift) * t
            out.append(points[k] + move)
        }
        return out
    }

    // MARK: Deleting a stop

    /// The legs left after stop `id` is deleted. Here `from` and `to` are stop IDS (as stored in tour.json), not
    /// indices, so the other stops keep their ids and folders.
    ///
    /// Every leg that touches the deleted stop is turned to point at it; each pair of such legs becomes one leg
    /// from one neighbour to the other whose points are the first leg's walk into the stop followed by the second
    /// leg's walk out of it. So for a chain P → X → N, deleting X leaves one leg P → N along the path actually
    /// walked through X, and the link rules keep following where the person walked. A leg with no partner (X was
    /// the first or last stop) is dropped. The joined legs take the place of the first leg that touched X; the
    /// other legs keep their order.
    static func removeStop(_ id: Int, legs: [Leg]) -> [Leg] {
        var touching: [(other: Int, inward: [SIMD3<Float>])] = []
        var firstSlot = -1
        var kept: [Leg] = []
        for leg in legs {
            let intoStop = leg.to == id
            let outOfStop = leg.from == id
            if !intoStop && !outOfStop {
                kept.append(leg)
                continue
            }
            if firstSlot < 0 { firstSlot = kept.count }
            if intoStop && outOfStop { continue }            // a leg from the stop to itself: nothing to keep
            if intoStop {
                touching.append((other: leg.from, inward: leg.points))
            } else {
                touching.append((other: leg.to, inward: Array(leg.points.reversed())))
            }
        }
        guard firstSlot >= 0 else { return legs }
        var joined: [Leg] = []
        if touching.count > 1 {
            for a in 0..<(touching.count - 1) {
                for b in (a + 1)..<touching.count {
                    let start = touching[a]
                    let end = touching[b]
                    if start.other == end.other { continue }
                    // start.inward ends at the deleted stop; end.inward reversed starts there (drop the repeat).
                    var points: [SIMD3<Float>] = start.inward
                    let outward: [SIMD3<Float>] = Array(end.inward.reversed())
                    points.append(contentsOf: points.isEmpty ? outward : Array(outward.dropFirst()))
                    joined.append(Leg(from: start.other, to: end.other, points: points))
                }
            }
        }
        kept.insert(contentsOf: joined, at: firstSlot)
        return kept
    }

    // MARK: Heading of a retaken stop
    //
    // Conventions (read from the code):
    // - A heading is atan2(x, -z) of a horizontal direction: 0 is ARKit's -z, growing toward +x. The capture model
    //   (`cameraHeading`), the stitcher (longitude of a column) and the viewer (`heading`) all use it.
    // - A tour stop is stitched with centreYaw 0, so the panorama's column at longitude L shows what lay at
    //   heading L in the session it was captured in (its middle shows heading 0).
    // - The viewer turns the panorama sphere by `rotation` about y (SceneKit eulerAngles.y, the usual right-handed
    //   turn). That carries a direction at heading h to heading h - rotation. So what was at session heading L is
    //   drawn at tour heading L - rotation; the floor arrows are placed in tour coordinates and are not turned.
    //   (At finish, `rotation` is the yaw ARKit later gave the anchor left at the stop: same convention.)
    //
    // Retake: the old panorama's middle (session heading 0) is at tour heading -oldRotation. The person faces the
    // way the middle of the old panorama looks and starts; the new session's heading then is `faced`. For the
    // new panorama that direction must land on the same tour heading:
    //     faced - newRotation = -oldRotation   so   newRotation = faced + oldRotation.
    // The error in the result is exactly how far the person was from facing the old middle (by eye, typically a
    // few degrees, maybe 5 to 10 with a plain wall in view), plus ARKit's yaw drift during the retake (small).

    /// The tour heading at which the viewer draws what lay at `panoramaHeading` in the panorama's own session.
    static func tourHeading(panoramaHeading: Float, rotation: Float) -> Float {
        wrap(panoramaHeading - rotation)
    }

    /// `rotation` for a retaken stop whose capture started facing `faced` (new session's heading) while the
    /// person matched the middle of the old panorama, whose rotation was `oldRotation`.
    static func retakeRotation(oldRotation: Float, faced: Float) -> Float {
        wrap(faced + oldRotation)
    }

    /// An angle in -pi...pi.
    static func wrap(_ angle: Float) -> Float {
        var a = angle
        let full = 2 * Float.pi
        while a > Float.pi { a -= full }
        while a < -Float.pi { a += full }
        return a
    }

    // MARK: Floors (plan B4)
    //
    // A stop's height is the phone's height while its 360 was taken (ARKit y). Sorted by height, a gap of more than
    // `floorGap` between two consecutive stops starts a new floor; floor 0 is the lowest. Floors are always worked out
    // from the stops (never stored), so they stay right after a stop is deleted or retaken. A stop half way up a
    // staircase can join two floors into one (each gap is then under 1.8 m); that only shows both floors at once.

    static let floorGap: Float = 1.8

    /// The floor of every stop (same order as `heights`). Equal heights always share a floor.
    static func floors(heights: [Float]) -> [Int] {
        var out = [Int](repeating: 0, count: heights.count)
        guard heights.count > 1 else { return out }
        let order: [Int] = heights.indices.sorted { a, b in heights[a] != heights[b] ? heights[a] < heights[b] : a < b }
        var floor = 0
        for k in 1..<order.count {
            let gap: Float = heights[order[k]] - heights[order[k - 1]]
            if gap > floorGap { floor += 1 }
            out[order[k]] = floor
        }
        return out
    }

    /// How many floors `floors` (from `floors(heights:)`) holds; 1 for an empty tour.
    static func floorCount(_ floors: [Int]) -> Int {
        (floors.max() ?? 0) + 1
    }

    /// The floor of the stop nearest in height to `height` (for the phone while capturing, and for the two ends of
    /// a walked leg, which are the positions of its two stops). 0 with no stops.
    static func floor(ofHeight height: Float, heights: [Float], floors: [Int]) -> Int {
        var best = -1
        var bestGap = Float.greatestFiniteMagnitude
        for k in heights.indices where k < floors.count {
            let gap = abs(heights[k] - height)
            if gap < bestGap { bestGap = gap; best = k }
        }
        return best >= 0 ? floors[best] : 0
    }

    /// How a walked leg is drawn on a map showing floor `shown`.
    enum LegLook: Equatable {
        /// Both ends on another floor.
        case otherFloor
        /// Both ends on this floor.
        case plain
        /// One end on this floor and the other elsewhere (stairs): drawn, with a stairs mark at the end on the
        /// other floor (`markAtEnd` true: the last point; false: the first).
        case stairs(markAtEnd: Bool)
    }

    static func legLook(fromFloor: Int, toFloor: Int, shown: Int) -> LegLook {
        if fromFloor == shown && toFloor == shown { return .plain }
        if fromFloor == shown { return .stairs(markAtEnd: true) }
        if toFloor == shown { return .stairs(markAtEnd: false) }
        return .otherFloor
    }
}
