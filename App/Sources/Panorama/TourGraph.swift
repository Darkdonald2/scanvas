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
}
