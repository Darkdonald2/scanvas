import Foundation
import simd

/// Limits for the finish check (plan A5).
enum FinishCheckLimits {
    /// The check is skipped (Finish works as before) when less than this share of the surface is not photographed…
    static let maxNotPhotographed: Double = 0.08
    /// …and less than this share is weak or not photographed.
    static let maxWeakOrNot: Double = 0.25
    /// If the check takes longer than this (seconds), the sheet opens without numbers so Finish never waits on it.
    static let waitSeconds: Double = 1.5
}

/// How much of the mesh surface is well, weakly or not photographed, by area (plan A5). Each face counts with its
/// area, at the coverage level of its centroid.
struct CoverageShares: Equatable {
    var goodArea: Double = 0
    var weakArea: Double = 0
    var noneArea: Double = 0
    var faces = 0

    var totalArea: Double { goodArea + weakArea + noneArea }
    var good: Double { totalArea > 0 ? goodArea / totalArea : 0 }
    var weak: Double { totalArea > 0 ? weakArea / totalArea : 0 }
    var none: Double { totalArea > 0 ? noneArea / totalArea : 0 }

    mutating func add(_ level: Coverage.Level, area: Double) {
        switch level {
        case .good: goodArea += area
        case .weak: weakArea += area
        case .none: noneArea += area
        }
        faces += 1
    }

    /// Good enough to finish without asking (or nothing to judge).
    var isGood: Bool {
        guard totalArea > 0 else { return true }
        let notPhotographed = none < FinishCheckLimits.maxNotPhotographed
        let notWeak = weak + none < FinishCheckLimits.maxWeakOrNot
        return notPhotographed && notWeak
    }

    /// Whole percentages that add up to 100 (largest remainder), so the sheet never shows 99 % or 101 %.
    var percentages: (good: Int, weak: Int, none: Int) {
        guard totalArea > 0 else { return (0, 0, 0) }
        let exact: [Double] = [good * 100, weak * 100, none * 100]
        var whole: [Int] = exact.map { Int($0.rounded(.down)) }
        var left = 100 - whole.reduce(0, +)
        let order = (0..<3).sorted { (exact[$0] - Double(whole[$0])) > (exact[$1] - Double(whole[$1])) }
        var k = 0
        while left > 0 {
            whole[order[k % 3]] += 1
            left -= 1
            k += 1
        }
        return (whole[0], whole[1], whole[2])
    }

    /// "82% well photographed, 11% weak, 7% not photographed".
    var text: String {
        let p = percentages
        return "\(p.good)% well photographed, \(p.weak)% weak, \(p.none)% not photographed"
    }

    /// One line saying what to do about it.
    var verdict: String {
        if totalArea <= 0 { return NSLocalizedString("Nothing to judge yet.", comment: "") }
        if none >= FinishCheckLimits.maxNotPhotographed {
            return NSLocalizedString("Some surfaces have no photo yet and will look blurry. Walk past the clear areas with the phone pointed at them.", comment: "")
        }
        if weak + none >= FinishCheckLimits.maxWeakOrNot {
            return NSLocalizedString("Much of the surface is only weakly photographed. Go closer to the amber areas and face them.", comment: "")
        }
        return NSLocalizedString("Coverage looks good.", comment: "")
    }
}

enum FinishCheck {
    /// Adds one mesh piece (world-space vertices, three indices per face) to `shares`: each face's area, at the
    /// coverage level of its centroid. Faces with a bad index or zero area are skipped. Any queue (`Coverage` locks).
    static func add(vertices: [SIMD3<Float>], faces: [UInt32], coverage: Coverage, to shares: inout CoverageShares) {
        let count = faces.count / 3
        guard count > 0 else { return }
        var centroids: [SIMD3<Float>] = []
        var areas: [Double] = []
        centroids.reserveCapacity(count)
        areas.reserveCapacity(count)
        let n = vertices.count
        for t in 0..<count {
            let ia = Int(faces[3 * t]), ib = Int(faces[3 * t + 1]), ic = Int(faces[3 * t + 2])
            guard ia < n, ib < n, ic < n else { continue }
            let a = vertices[ia], b = vertices[ib], c = vertices[ic]
            let cross: SIMD3<Float> = simd_cross(b - a, c - a)
            let area = Double(simd_length(cross)) / 2
            guard area > 0, area.isFinite else { continue }
            let centre: SIMD3<Float> = (a + b + c) / 3
            centroids.append(centre)
            areas.append(area)
        }
        let levels = coverage.levels(at: centroids)
        for i in 0..<levels.count { shares.add(levels[i], area: areas[i]) }
    }

    /// The line for processing.txt (it extends the "coverage:" line).
    static func note(shares: CoverageShares?, stillChecking: Bool, sheets: Int, keptScanning: Int) -> String {
        var s = "finish check: "
        if let shares, shares.totalArea > 0 {
            s += shares.text + " (share of mesh surface area, \(shares.faces) faces)"
        } else if stillChecking {
            s += "not done when Finish was tapped (over \(FinishCheckLimits.waitSeconds) s)"
        } else {
            s += "no surface to judge"
        }
        s += ", sheet shown \(sheets) times, kept scanning \(keptScanning) times"
        return s
    }
}
