// Checks floor area, wall area, ceiling height and volume (plan D2, App/Sources/Process/Quantities.swift).
// Built and run by CI:
//   swiftc -O App/Sources/Models/PlanModel.swift App/Sources/Process/Quantities.swift Tests/Quantities/main.swift \
//     -o quantities-test && ./quantities-test
//
// Meshes are built like the app's: metres, Y up, flat-shaded boxes with their corners repeated per face (the edge
// count joins them). A room scanned from inside has its faces pointing into the room; a solid object (a cube, a
// table top) has them pointing out.

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}
func near(_ a: Float?, _ b: Float, _ tol: Float = 1e-3) -> Bool {
    guard let a else { return false }
    return abs(a - b) <= tol
}
func show(_ v: Float?) -> String { v.map { String(format: "%.4f", $0) } ?? "nil" }

struct Mesh {
    var positions: [SIMD3<Float>] = []
    var indices: [UInt32] = []

    /// A quad as two triangles, wound so that its normal points along `facing`.
    mutating func quad(_ p: [SIMD3<Float>], facing: SIMD3<Float>) {
        var q = p
        let n: SIMD3<Float> = simd_cross(q[1] - q[0], q[2] - q[0])
        if simd_dot(n, facing) < 0 { q.reverse() }
        let base = UInt32(positions.count)
        positions += q
        indices += [base, base + 1, base + 2, base, base + 2, base + 3]
    }

    /// An axis-aligned box. `inward`: faces point into the box (a room seen from inside), else out of it.
    /// `skip` leaves faces out: "top", "bottom".
    mutating func box(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>, inward: Bool, skip: Set<String> = []) {
        let s: Float = inward ? -1 : 1
        let x0 = lo.x, y0 = lo.y, z0 = lo.z, x1 = hi.x, y1 = hi.y, z1 = hi.z
        if !skip.contains("bottom") {
            quad([SIMD3(x0, y0, z0), SIMD3(x1, y0, z0), SIMD3(x1, y0, z1), SIMD3(x0, y0, z1)], facing: SIMD3(0, -s, 0))
        }
        if !skip.contains("top") {
            quad([SIMD3(x0, y1, z0), SIMD3(x1, y1, z0), SIMD3(x1, y1, z1), SIMD3(x0, y1, z1)], facing: SIMD3(0, s, 0))
        }
        quad([SIMD3(x0, y0, z0), SIMD3(x0, y1, z0), SIMD3(x0, y1, z1), SIMD3(x0, y0, z1)], facing: SIMD3(-s, 0, 0))
        quad([SIMD3(x1, y0, z0), SIMD3(x1, y1, z0), SIMD3(x1, y1, z1), SIMD3(x1, y0, z1)], facing: SIMD3(s, 0, 0))
        quad([SIMD3(x0, y0, z0), SIMD3(x1, y0, z0), SIMD3(x1, y1, z0), SIMD3(x0, y1, z0)], facing: SIMD3(0, 0, -s))
        quad([SIMD3(x0, y0, z1), SIMD3(x1, y0, z1), SIMD3(x1, y1, z1), SIMD3(x0, y1, z1)], facing: SIMD3(0, 0, s))
    }

    /// A horizontal rectangle at height y facing up.
    mutating func floorPatch(x0: Float, z0: Float, x1: Float, z1: Float, y: Float) {
        quad([SIMD3(x0, y, z0), SIMD3(x1, y, z0), SIMD3(x1, y, z1), SIMD3(x0, y, z1)], facing: SIMD3(0, 1, 0))
    }

    func quantities() -> SpaceQuantities { SpaceQuantities.compute(positions: positions, indices: indices) }
}

// MARK: Space scans

print("Unit cube, faces pointing out (a solid):")
var cube = Mesh()
cube.box(SIMD3(0, 0, 0), SIMD3(1, 1, 1), inward: false)
let cq = cube.quantities()
check(near(cq.floorArea, 1), "floor area 1 m² (got \(show(cq.floorArea)))")
check(near(cq.volume, 1), "volume 1 m³ (got \(show(cq.volume)))")
check(near(cq.ceilingHeight, 1), "height 1 m (got \(show(cq.ceilingHeight)))")
check(near(cq.floorHeight, 0), "floor at y = 0 (got \(show(cq.floorHeight)))")
check(near(cq.boundaryEdgeShare, 0, 1e-6), "closed: no open edges after joining repeated corners")
check(cq.flippedNormals, "outward normals are recognised and reversed")
check(near(cq.volumeEstimate, 1), "estimate 1 m³")

print("Unit cube, faces pointing in (a room seen from inside), moved and raised:")
var cubeIn = Mesh()
cubeIn.box(SIMD3(10, -1.3, 5), SIMD3(11, -0.3, 6), inward: true)
let ciq = cubeIn.quantities()
check(near(ciq.floorArea, 1), "floor area 1 m² (got \(show(ciq.floorArea)))")
check(near(ciq.volume, 1), "volume 1 m³ (got \(show(ciq.volume)))")
check(near(ciq.ceilingHeight, 1), "height 1 m (got \(show(ciq.ceilingHeight)))")
check(near(ciq.floorHeight, -1.3), "floor at y = -1.3 (got \(show(ciq.floorHeight)))")
check(!ciq.flippedNormals, "inward normals are kept")

// Room 4 × 3 × 2.5 m with a table top (1.2 × 0.8 m slab, 4 cm thick, top at 0.75 m) standing in it.
// Rule: only up-facing faces within 15 cm of the floor height count as floor, so the table top never adds to the
// floor area; floor hidden under the table is not counted (it is not in the scan), so a real scan's floor area
// is short by the table's footprint.
let slabLo = SIMD3<Float>(1.0, 0.71, 1.0), slabHi = SIMD3<Float>(2.2, 0.75, 1.8)
let slabVolume: Float = 1.2 * 0.04 * 0.8
print("Closed room 4 x 3 x 2.5 m with a table top inside:")
var room = Mesh()
room.box(SIMD3(0, 0, 0), SIMD3(4, 2.5, 3), inward: true)
room.box(slabLo, slabHi, inward: false)
let rq = room.quantities()
check(near(rq.floorArea, 12), "floor area 12 m², table top not added (got \(show(rq.floorArea)))")
check(near(rq.floorHeight, 0), "floor at 0, not at the table top (got \(show(rq.floorHeight)))")
check(near(rq.ceilingHeight, 2.5), "ceiling height 2.5 m, table underside ignored (got \(show(rq.ceilingHeight)))")
check(near(rq.volume, 30 - slabVolume), "volume 30 m³ less the slab (got \(show(rq.volume)))")
check(near(rq.volumeEstimate, 30), "estimate floor x height = 30 m³ (got \(show(rq.volumeEstimate)))")

print("Room scanned for real: floor missing under the table, so the mesh is open there:")
var scanned = Mesh()
scanned.box(SIMD3(0, 0, 0), SIMD3(4, 2.5, 3), inward: true, skip: ["bottom"])
scanned.floorPatch(x0: 0, z0: 0, x1: 4, z1: 1.0, y: 0)        // in front of the table
scanned.floorPatch(x0: 0, z0: 1.8, x1: 4, z1: 3, y: 0)        // behind it
scanned.floorPatch(x0: 0, z0: 1.0, x1: 1.0, z1: 1.8, y: 0)    // left of it
scanned.floorPatch(x0: 2.2, z0: 1.0, x1: 4, z1: 1.8, y: 0)    // right of it
scanned.box(slabLo, slabHi, inward: false)
let sq = scanned.quantities()
check(near(sq.floorArea, 12 - 0.96), "floor area 12 m² less the table footprint (got \(show(sq.floorArea)))")
check(near(sq.ceilingHeight, 2.5), "ceiling height 2.5 m")
check(sq.volume == nil, "no volume: the floor has a hole")
check(sq.volumeNote == SpaceQuantities.openingsNote, "reason: the scan has openings (got \(sq.volumeNote ?? "nil"))")
check(near(sq.volumeEstimate, (12 - 0.96) * 2.5), "estimate floor x height (got \(show(sq.volumeEstimate)))")

print("Open box (no ceiling):")
var open = Mesh()
open.box(SIMD3(0, 0, 0), SIMD3(4, 2.5, 3), inward: true, skip: ["top"])
let oq = open.quantities()
check(near(oq.floorArea, 12), "floor area 12 m² (got \(show(oq.floorArea)))")
check(oq.volume == nil, "volume not available")
check(oq.volumeNote == SpaceQuantities.openingsNote, "reason: the scan has openings")
check((oq.boundaryEdgeShare ?? 0) > 0.02, "open edge share above 2 % (got \(show(oq.boundaryEdgeShare)))")
check(oq.ceilingHeight == nil, "no ceiling")
check(oq.volumeEstimate == nil, "no estimate without a ceiling")

print("Little floor seen, a big table top, a bit of noise below the floor:")
var sparse = Mesh()
sparse.floorPatch(x0: 0, z0: 0, x1: 2, z1: 1, y: 0.02)        // 2 m² of floor
sparse.floorPatch(x0: 3, z0: 0, x1: 4, z1: 1, y: 0.75)        // 1 m² table top: strong (50 %) but higher
sparse.floorPatch(x0: 5, z0: 0, x1: 5.3, z1: 0.3, y: -0.6)    // 0.09 m² noise: below 25 %, ignored
let spq = sparse.quantities()
check(near(spq.floorHeight, 0.02), "floor is the lowest strong level (got \(show(spq.floorHeight)))")
check(near(spq.floorArea, 2), "floor area 2 m² (got \(show(spq.floorArea)))")

print("Sloping floor faces (20 degrees) still count; steep ones (40 degrees) do not:")
var slope = Mesh()
let t20: Float = tan(20 * Float.pi / 180), t40: Float = tan(40 * Float.pi / 180)
slope.floorPatch(x0: 0, z0: 0, x1: 1, z1: 1, y: 0)
slope.quad([SIMD3(1, 0, 0), SIMD3(1.1, 0.1 * t20, 0), SIMD3(1.1, 0.1 * t20, 1), SIMD3(1, 0, 1)], facing: SIMD3(0, 1, 0))
slope.quad([SIMD3(2, 0, 0), SIMD3(2.1, 0.1 * t40, 0), SIMD3(2.1, 0.1 * t40, 1), SIMD3(2, 0, 1)], facing: SIMD3(0, 1, 0))
let slq = slope.quantities()
let slopeArea: Float = 0.1 / cos(20 * Float.pi / 180)
check(near(slq.floorArea, 1 + slopeArea), "floor area 1 m² + the 20 degree strip (got \(show(slq.floorArea)))")

print("Degenerate input does not crash:")
let empty = SpaceQuantities.compute(positions: [], indices: [])
check(empty.floorArea == nil && empty.volume == nil && empty.ceilingHeight == nil, "empty mesh gives nothing")
let flat = SpaceQuantities.compute(positions: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(2, 0, 0), SIMD3(0, 0, 0)],
                                   indices: [0, 1, 2, 0, 3, 1, 1, 1, 1])
check(flat.floorArea == nil && flat.volume == nil, "zero-area triangles give nothing")
let bad = SpaceQuantities.compute(positions: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(Float.nan, 0, 1)],
                                  indices: [0, 1, 2, 0, 1, 7, 0, 1])
check(bad.floorArea == nil, "NaN corner, index out of range and a partial triangle are skipped")
var mixed = Mesh()
mixed.floorPatch(x0: 0, z0: 0, x1: 1, z1: 1, y: 0)
mixed.positions.append(SIMD3(0.5, 0, 0.5))
mixed.indices += [0, 0, 4]
let mq = mixed.quantities()
check(near(mq.floorArea, 1), "a zero-area triangle beside a real floor changes nothing (got \(show(mq.floorArea)))")

// MARK: Room scans (plan coordinates: X right, Y forward, Z up, floor at 0)

func wall(_ a: SIMD2<Float>, _ b: SIMD2<Float>, height: Float = 2.5) -> PlanElement {
    let d: SIMD2<Float> = b - a
    let c: SIMD2<Float> = (a + b) / 2
    return PlanElement(id: UUID(), parentID: nil, kind: .wall, label: "wall", center: SIMD3(c.x, c.y, height / 2),
                       yaw: atan2(d.y, d.x), size: SIMD3(simd_length(d), 0.1, height))
}

// L shape: 4 × 4 minus the 2 × 2 corner = 12 m².
let lShape: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(4, 0), SIMD2(4, 2), SIMD2(2, 2), SIMD2(2, 4), SIMD2(0, 4)]
var lWalls: [PlanElement] = []
for i in 0..<lShape.count { lWalls.append(wall(lShape[i], lShape[(i + 1) % lShape.count], height: 2.6)) }

print("L-shaped room with a floor outline:")
var lPlan = PlanModel()
lPlan.elements = lWalls
lPlan.floors = [lShape]
let lq = RoomQuantities.compute(lPlan)
check(near(lq.floorArea, 12), "floor area 12 m² (got \(show(lq.floorArea)))")
check(lq.floorSource == .plan, "from the plan's floor outline")
check(near(lq.ceilingHeight, 2.6), "ceiling height 2.6 m")
check(near(lq.volume, 31.2, 1e-2), "volume 31.2 m³ (got \(show(lq.volume)))")
check(near(lq.wallGrossArea, 16 * 2.6, 1e-2), "wall area 16 m x 2.6 m (got \(show(lq.wallGrossArea)))")

print("L-shaped room without a floor outline, walls in a closed loop (shuffled, slightly apart at corners):")
var loosePlan = PlanModel()
var shuffled = [lWalls[3], lWalls[0], lWalls[5], lWalls[2], lWalls[4], lWalls[1]]
shuffled[1].center.x += 0.03
loosePlan.elements = shuffled
let looseQ = RoomQuantities.compute(loosePlan)
check(looseQ.floorSource == .walls, "derived from the walls")
check(near(looseQ.floorArea, 12, 0.15), "floor area about 12 m² (got \(show(looseQ.floorArea)))")

print("Walls that do not close: area not available, no hull guessed:")
var gapPlan = PlanModel()
gapPlan.elements = Array(lWalls.dropLast())
let gq = RoomQuantities.compute(gapPlan)
check(gq.floorArea == nil && gq.floorSource == .unavailable, "floor area unavailable")
check(gq.volume == nil, "volume unavailable")
check(gq.floorNote != nil, "with a reason")
check(near(gq.wallGrossArea, (16 - 4) * 2.6, 1e-2), "wall area still given (last wall, 4 m, left out) (got \(show(gq.wallGrossArea)))")

print("A 4 m x 2.5 m wall with a door (0.9 x 2.1 m, linked) and a window (1.2 x 1.0 m, on the wall line):")
let w = wall(SIMD2(0, 0), SIMD2(4, 0))
let door = PlanElement(id: UUID(), parentID: w.id, kind: .door, label: "door", center: SIMD3(1, 0, 1.05), yaw: 0,
                       size: SIMD3(0.9, 0.05, 2.1))
let window = PlanElement(id: UUID(), parentID: nil, kind: .window, label: "window", center: SIMD3(3, 0.02, 1.4), yaw: 0,
                         size: SIMD3(1.2, 0.05, 1.0))
let elsewhere = PlanElement(id: UUID(), parentID: UUID(), kind: .door, label: "door", center: SIMD3(2, 0, 1.05), yaw: 0,
                            size: SIMD3(0.9, 0.05, 2.1))
var wallPlan = PlanModel()
wallPlan.elements = [w, door, window, elsewhere]
let wq = RoomQuantities.compute(wallPlan)
check(wq.walls.count == 1, "one wall")
if let r = wq.walls.first {
    check(near(r.grossArea, 10), "gross 10 m² (got \(show(r.grossArea)))")
    check(near(r.openingArea, 1.89 + 1.2), "openings 3.09 m², the other wall's door ignored (got \(show(r.openingArea)))")
    check(near(r.netArea, 10 - 3.09), "net 6.91 m² (got \(show(r.netArea)))")
    check(r.openingCount == 2, "two openings")
}
check(near(wq.wallNetArea, 6.91), "total net wall area 6.91 m²")
check(wq.floorArea == nil, "single wall: no floor area")

print("Overlapping openings are subtracted once:")
let u = Quantities.unionArea([SIMD4(0, 0, 2, 1), SIMD4(1, 0, 3, 1), SIMD4(5, 5, 5, 6)])
check(near(u, 3), "union of two overlapping 2 x 1 rectangles is 3 (got \(u))")

print("Empty plan:")
let eq = RoomQuantities.compute(PlanModel())
check(eq.floorArea == nil && eq.volume == nil && eq.ceilingHeight == nil && eq.walls.isEmpty, "nothing, no crash")

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All quantity checks passed")
