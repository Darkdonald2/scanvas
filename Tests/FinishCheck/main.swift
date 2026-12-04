// Checks the finish check's sums (plan A5). Built and run by CI on a Mac:
//   swiftc -O -wmo App/Sources/Process/Coverage.swift App/Sources/Process/FinishCheck.swift \
//     Tests/FinishCheck/main.swift -o finish-check-test && ./finish-check-test
//
// 1. Percentages: whole numbers that add up to 100, in the sheet's wording. 2. Thresholds: when the sheet is
// skipped. 3. Area weighting against a real coverage model: a photographed wall, a far (weak) wall and an
// unphotographed patch, each counted by area, not by face count.

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

print("1. Percentages")
do {
    var s = CoverageShares()
    s.add(.good, area: 0.82)
    s.add(.weak, area: 0.11)
    s.add(.none, area: 0.07)
    check(s.text == "82% well photographed, 11% weak, 7% not photographed", "wording (\(s.text))")
    var thirds = CoverageShares()
    thirds.add(.good, area: 1)
    thirds.add(.weak, area: 1)
    thirds.add(.none, area: 1)
    let p = thirds.percentages
    check(p.good + p.weak + p.none == 100, "thirds add up to 100 (\(p))")
    var odd = CoverageShares()
    odd.add(.good, area: 0.996)
    odd.add(.weak, area: 0.002)
    odd.add(.none, area: 0.002)
    let q = odd.percentages
    check(q.good + q.weak + q.none == 100 && q.good == 100, "99.6 / 0.2 / 0.2 shows as 100 / 0 / 0 (\(q))")
    let empty = CoverageShares()
    let ep = empty.percentages
    check(empty.totalArea == 0 && empty.isGood && ep.good + ep.weak + ep.none == 0, "empty: nothing to judge, no sheet")
}

print("2. Thresholds")
do {
    func shares(_ g: Double, _ w: Double, _ n: Double) -> CoverageShares {
        var s = CoverageShares()
        s.add(.good, area: g); s.add(.weak, area: w); s.add(.none, area: n)
        return s
    }
    check(shares(0.90, 0.05, 0.05).isGood, "90/5/5: no sheet")
    check(!shares(0.81, 0.105, 0.085).isGood, "8.5% not photographed: sheet")
    check(shares(0.76, 0.17, 0.07).isGood, "76/17/7 (weak+none 24%): no sheet")
    check(!shares(0.74, 0.21, 0.05).isGood, "74/21/5 (weak+none 26%): sheet")
    check(shares(0.81, 0.105, 0.085).verdict.contains("no photo"), "verdict names the unphotographed surface")
    check(shares(0.70, 0.27, 0.03).verdict.contains("weakly"), "verdict names weak coverage")
    check(shares(0.95, 0.03, 0.02).verdict == "Coverage looks good.", "good verdict")
}

print("3. Area weighting against a coverage model")
do {
    let coverage = Coverage()
    // Depth samples every 2.5 cm on two walls in the z = 0 plane, facing +z.
    func wall(x0: Float, x1: Float) -> [SIMD3<Float>] {
        var pts: [SIMD3<Float>] = []
        var x = x0
        while x <= x1 + 1e-4 {
            var y: Float = 0
            while y <= 1.0 + 1e-4 { pts.append(SIMD3<Float>(x, y, 0)); y += 0.025 }
            x += 0.025
        }
        return pts
    }
    let near = wall(x0: 0, x1: 1)
    coverage.add(points: near, normals: Array(repeating: SIMD3<Float>(0, 0, 1), count: near.count),
                 camera: SIMD3<Float>(0.5, 0.5, 1), sharp: true)
    // The second wall is only seen from 5 m: weak.
    let far = wall(x0: 3, x1: 3.5)
    coverage.add(points: far, normals: Array(repeating: SIMD3<Float>(0, 0, 1), count: far.count),
                 camera: SIMD3<Float>(3.25, 0.5, 5), sharp: true)
    check(coverage.level(at: SIMD3<Float>(0.5, 0.5, 0)) == .good, "test model: near wall good")
    check(coverage.level(at: SIMD3<Float>(3.25, 0.5, 0)) == .weak, "test model: far wall weak")

    // Mesh: the near wall as 2 big triangles (1 m²), the far wall as 2 triangles (0.5 m²), and an unphotographed
    // patch at x = 8 split into 200 tiny triangles (0.25 m² in all). By count the patch is 98 %; by area 14 %.
    var vertices: [SIMD3<Float>] = []
    var faces: [UInt32] = []
    func quad(_ x0: Float, _ y0: Float, _ w: Float, _ h: Float) {
        let b = UInt32(vertices.count)
        vertices += [SIMD3<Float>(x0, y0, 0), SIMD3<Float>(x0 + w, y0, 0),
                     SIMD3<Float>(x0, y0 + h, 0), SIMD3<Float>(x0 + w, y0 + h, 0)]
        faces += [b, b + 1, b + 3, b, b + 3, b + 2]
    }
    quad(0, 0, 1, 1)
    quad(3, 0, 0.5, 1)
    for i in 0..<10 {
        for j in 0..<10 { quad(8 + Float(i) * 0.05, Float(j) * 0.05, 0.05, 0.05) }
    }
    faces += [0, 0, 1]                        // a collapsed face: skipped
    faces += [0, 1, 99_999]                   // a bad index: skipped
    var shares = CoverageShares()
    FinishCheck.add(vertices: vertices, faces: faces, coverage: coverage, to: &shares)
    print("   " + shares.text + ", \(shares.faces) faces")
    check(shares.faces == 204, "204 faces counted (\(shares.faces))")
    check(abs(shares.totalArea - 1.75) < 1e-4, "total area 1.75 m² (\(shares.totalArea))")
    let p = shares.percentages
    check(p.good == 57 && p.weak == 29 && p.none == 14, "57 / 29 / 14 by area (\(p))")
    check(!shares.isGood, "weak + none 43%: the sheet is shown")

    let line = FinishCheck.note(shares: shares, stillChecking: false, sheets: 1, keptScanning: 0)
    check(line.hasPrefix("finish check: 57% well photographed"), "processing.txt note (\(line))")
    let slow = FinishCheck.note(shares: nil, stillChecking: true, sheets: 1, keptScanning: 2)
    check(slow.contains("not done"), "note when Finish was tapped before the check ended (\(slow))")
}

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All finish check checks passed")
