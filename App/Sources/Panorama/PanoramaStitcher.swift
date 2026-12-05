import Foundation
import CoreGraphics
import ImageIO
import simd

// Turns the photos of a 360 capture into one equirectangular panorama (2:1, longitude across, latitude down).
// Only Foundation, CoreGraphics, ImageIO and simd are used, so the same file also builds into a command-line
// test on a Mac (Tests/Panorama), which checks it against a synthetic scene.
//
// Steps:
//  1. Load every photo at the resolution the output needs.
//  2. Fine-tune where each photo points. ARKit's directions are good but often a fraction of a degree off,
//     which shows as doubled edges. For every pair of overlapping photos, both are projected onto a shared
//     flat patch where they overlap, and the shift that lines them up best is measured (normalised cross-
//     correlation). One small rotation per photo is then solved that agrees with all those shifts. If that
//     makes things worse, ARKit's directions are kept.
//  3. Even out brightness between photos (one gain per photo and colour, from the overlaps).
//  4. Paint the panorama: each output pixel is a weighted mix of the photos that see it, weighted toward
//     each photo's centre so changes from one photo to the next are gradual.
//  5. Fill anything no photo saw (usually straight down) with the surrounding colours.
//  6. Optionally cover the floor straight down (the photographer's feet and shadow), see `applyFloorPatch`.
//
// Bright windows (plan C1): a photo may come with a second, darker copy taken from the same pose (`dark`). Before
// anything else the pair is fused into one image (`fuseDark`): where the normal photo is nearly white, the dark
// photo, scaled back up by the exposure ratio, takes over; highlights are then compressed with a soft knee so the
// result still fits in 8 bits. Captures without dark photos are stitched exactly as before.

/// One photo of a 360 capture: where the camera pointed and its lens, in ARKit's conventions.
struct PanoShot: Codable {
    var file: String
    /// Size of the image the intrinsics below refer to.
    var width: Int
    var height: Int
    var fx: Double
    var fy: Double
    var cx: Double
    var cy: Double
    /// Camera-to-world rotation, row-major. Camera axes: x right, y up (in the image), looking along -z.
    var rotation: [Double]
    /// Plan C1: true when a second photo about 2 stops darker was taken from the same pose, saved as
    /// `darkName(for: file)`. Nil in captures made before (and for photos that didn't need one).
    var dark: Bool?
    /// How many times less light the dark photo got (exposure time × ISO), as set on the camera. The stitcher
    /// measures the real ratio from the two photos and uses this only when it can't.
    var darkRatio: Double?

    /// "shot_03.jpg" → "shot_03_dark.jpg".
    static func darkName(for file: String) -> String {
        let ext = (file as NSString).pathExtension
        let base = (file as NSString).deletingPathExtension
        return ext.isEmpty ? base + "_dark" : base + "_dark." + ext
    }

    var matrix: simd_double3x3 {
        get {
            simd_double3x3(rows: [SIMD3<Double>(rotation[0], rotation[1], rotation[2]),
                                  SIMD3<Double>(rotation[3], rotation[4], rotation[5]),
                                  SIMD3<Double>(rotation[6], rotation[7], rotation[8])])
        }
        set {
            var r = [Double](repeating: 0, count: 9)
            for row in 0..<3 { for col in 0..<3 { r[row * 3 + col] = newValue[col][row] } }
            rotation = r
        }
    }
}

/// What is saved next to the photos (shots.json).
struct PanoCapture: Codable {
    var version = 1
    var created = Date()
    var shots: [PanoShot]
}

enum PanoramaError: LocalizedError {
    case noShots
    case unreadable(String)
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .noShots: return NSLocalizedString("There are no photos to stitch.", comment: "")
        case .unreadable(let name): return String(format: NSLocalizedString("The photo %@ couldn't be read.", comment: ""), name)
        case .writeFailed: return NSLocalizedString("The panorama couldn't be saved.", comment: "")
        }
    }
}

struct PanoramaStitcher {
    struct Options {
        /// Output width in pixels (height is half). 8192 is what most 360 viewers expect.
        var width = 8192
        /// Fine-tune the photo directions by matching overlaps.
        var refine = true
        /// Even out brightness between photos.
        var gainCompensation = true
        /// Higher = narrower changeover between photos (less ghosting, more visible seams).
        var blendPower = 3
        /// World heading (radians, 0 = ARKit's -z, turning toward +x) at the middle of the panorama.
        /// nil puts the first photo in the middle. Tours use 0 so every stop shares the same axes.
        var centreYaw: Double? = nil
        /// Plan C1: fuse each photo with its dark copy where it has one. Off ignores dark photos.
        var fuseDark = true
        /// Plan C2: what to put straight down. Off by default here; the app passes the user's setting.
        var floorPatch = FloorPatch.off
        /// Drawn in the middle of the disc for `FloorPatch.disc` (white text on a clear background, square).
        var floorLabel: CGImage? = nil
    }

    /// Plan C2: what covers the floor below `floorPatchPitch`.
    enum FloorPatch: String, CaseIterable {
        /// Leave the photos as they are.
        case off
        /// Fill from the floor just around it, smoothly (the photographer's feet and shadow disappear).
        case blur
        /// A plain dark disc, with `floorLabel` in it.
        case disc
    }

    struct Report {
        var shots = 0
        var pairsMeasured = 0
        var pairsUsed = 0
        /// Typical misalignment between overlapping photos, in degrees, before and after fine-tuning.
        var misalignmentBefore = 0.0
        var misalignmentAfter = 0.0
        var refinementKept = false
        var largestCorrection = 0.0
        var gains: [SIMD3<Float>] = []
        var uncoveredFraction = 0.0
        var seconds = 0.0
        /// Plan C1: photos fused with their dark copy, and dark copies not used (unreadable, too little darker,
        /// or the phone moved between the two).
        var darkPhotos = 0
        var darkRejected = 0
        /// Plan C2: the floor patch applied, if any.
        var floorPatch: FloorPatch = .off

        var summary: String {
            var lines = ["shots: \(shots)"]
            if pairsMeasured > 0 {
                lines.append(String(format: "overlaps measured: %d, used: %d", pairsMeasured, pairsUsed))
                lines.append(String(format: "misalignment: %.2f° before, %.2f° after (%@)", misalignmentBefore, misalignmentAfter,
                                    refinementKept ? "kept" : "not kept, ARKit's directions used"))
                lines.append(String(format: "largest correction: %.2f°", largestCorrection))
            }
            if !gains.isEmpty {
                let g = gains.map { ($0.x + $0.y + $0.z) / 3 }
                lines.append(String(format: "brightness gains: %.2f to %.2f", g.min() ?? 1, g.max() ?? 1))
            }
            lines.append(String(format: "not seen by any photo: %.1f%%", uncoveredFraction * 100))
            if darkPhotos > 0 || darkRejected > 0 {
                lines.append("bright windows: \(darkPhotos) photos fused with a darker copy" + (darkRejected > 0 ? ", \(darkRejected) darker copies not used" : ""))
            }
            if floorPatch != .off {
                lines.append(String(format: "floor patch: %@ below %.0f°", floorPatch.rawValue, PanoramaStitcher.floorPatchPitch))
            }
            lines.append(String(format: "time: %.1f s", seconds))
            return lines.joined(separator: "\n")
        }
    }

    struct Output {
        var image: CGImage
        /// The directions actually used (after fine-tuning), camera-to-world, one per shot.
        var rotations: [simd_double3x3]
        var report: Report
    }

    typealias Progress = (Double, String) -> Void

    // MARK: - Stitching

    static func stitch(folder: URL, shots: [PanoShot], options: Options = Options(),
                       progress: Progress = { _, _ in }) throws -> Output {
        guard !shots.isEmpty else { throw PanoramaError.noShots }
        let start = Date()
        var report = Report()
        report.shots = shots.count
        let W = max(256, options.width / 2 * 2), H = W / 2

        // 1. Photos, at about the resolution the output needs (a little more, for sharpness).
        let pxPerRadian = Double(W) / (2 * .pi)
        var sources: [Source] = []
        for (i, shot) in shots.enumerated() {
            progress(0.25 * Double(i) / Double(shots.count), String(format: NSLocalizedString("Loading photo %lld of %lld", comment: ""), i + 1, shots.count))
            let scale = min(1.0, pxPerRadian * 1.15 / shot.fx)
            let maxPixel = Int((Double(max(shot.width, shot.height)) * scale).rounded())
            let source = try Source(url: folder.appendingPathComponent(shot.file), shot: shot, maxPixel: maxPixel)
            if options.fuseDark && shot.dark == true {
                // Plan C1. A dark copy that can't be read or doesn't fit is skipped, never fatal.
                let darkURL = folder.appendingPathComponent(PanoShot.darkName(for: shot.file))
                var used = false
                if let dark = try? Source(url: darkURL, shot: shot, maxPixel: maxPixel), dark.w == source.w, dark.h == source.h {
                    used = fuseDark(source, dark: dark, fullWidth: shot.width, storedRatio: shot.darkRatio)
                }
                if used { report.darkPhotos += 1 } else { report.darkRejected += 1 }
            }
            sources.append(source)
        }
        // Fused photos have their highlights compressed; the others get the same curve so they still match.
        let anyFused = sources.contains { $0.fused }
        if anyFused {
            for s in sources where !s.fused { applyToneCurve(s) }
        }

        // 2. Directions.
        let original = sources.map(\.rotation)
        if options.refine && sources.count > 1 {
            refine(sources, report: &report, progress: { f, s in progress(0.25 + 0.35 * f, s) })
            if !report.refinementKept {
                for (s, r) in zip(sources, original) { s.rotation = r }
            }
        }

        // 3. Brightness.
        if options.gainCompensation && sources.count > 1 {
            progress(0.62, NSLocalizedString("Matching brightness", comment: ""))
            // With fused photos, highlights (compressed differently from photo to photo near windows) are left out.
            let gains = gainCompensation(sources, brightLimit: anyFused ? Double(toneKneeByte) : 256)
            for (s, g) in zip(sources, gains) { s.gain = g }
            report.gains = gains
        }

        // 4 and 5. Paint, then fill.
        progress(0.65, NSLocalizedString("Painting the panorama", comment: ""))
        let forward = sources[0].rotation * SIMD3<Double>(0, 0, -1)
        let yaw0 = options.centreYaw ?? atan2(forward.x, -forward.z)   // by default the first photo is the middle
        let pixels = UnsafeMutablePointer<UInt8>.allocate(capacity: W * H * 4)
        defer { pixels.deallocate() }
        let covered = composite(sources, into: pixels, width: W, height: H, yaw0: yaw0, power: options.blendPower,
                                progress: { f in progress(0.65 + 0.3 * f, NSLocalizedString("Painting the panorama", comment: "")) })
        report.uncoveredFraction = 1 - Double(covered) / Double(W * H)
        if covered < W * H {
            progress(0.96, NSLocalizedString("Filling gaps", comment: ""))
            fillGaps(pixels, width: W, height: H)
        }
        if options.floorPatch != .off {
            progress(0.97, NSLocalizedString("Covering the floor", comment: ""))
            applyFloorPatch(pixels, width: W, height: H, mode: options.floorPatch, label: options.floorLabel)
            report.floorPatch = options.floorPatch
        }
        guard let image = makeImage(pixels, width: W, height: H) else { throw PanoramaError.writeFailed }
        report.seconds = Date().timeIntervalSince(start)
        progress(1, NSLocalizedString("Done", comment: ""))
        return Output(image: image, rotations: sources.map(\.rotation), report: report)
    }

    // MARK: - Photos in memory

    final class Source {
        let w: Int, h: Int
        let fx: Double, fy: Double, cx: Double, cy: Double
        let rgba: UnsafeMutablePointer<UInt8>
        var rotation: simd_double3x3
        var gain = SIMD3<Float>(1, 1, 1)
        /// Plan C1: fused with a dark copy (its pixels are on the compressed-highlight curve).
        var fused = false
        /// Small grey copy for alignment, with matching intrinsics.
        var grey: [Float] = []
        var gw = 0, gh = 0
        var gfx = 0.0, gfy = 0.0, gcx = 0.0, gcy = 0.0

        init(url: URL, shot: PanoShot, maxPixel: Int) throws {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw PanoramaError.unreadable(shot.file) }
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixel),
                                         kCGImageSourceCreateThumbnailWithTransform: false,
                                         kCGImageSourceShouldCacheImmediately: true]
            guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                throw PanoramaError.unreadable(shot.file)
            }
            w = img.width
            h = img.height
            rgba = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h * 4)
            guard let ctx = CGContext(data: rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                rgba.deallocate()
                throw PanoramaError.unreadable(shot.file)
            }
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            // Pixel centres are at whole numbers, so scaling keeps (c + 0.5) proportional.
            let s = Double(w) / Double(shot.width)
            fx = shot.fx * s
            fy = shot.fy * Double(h) / Double(shot.height)
            cx = (shot.cx + 0.5) * s - 0.5
            cy = (shot.cy + 0.5) * Double(h) / Double(shot.height) - 0.5
            rotation = shot.matrix
        }

        deinit { rgba.deallocate() }

        var centre: SIMD3<Double> { rotation * SIMD3<Double>(0, 0, -1) }

        /// Angle from the centre of the photo to its corner.
        var radius: Double {
            atan(sqrt(pow(Double(w) / 2 / fx, 2) + pow(Double(h) / 2 / fy, 2)))
        }

        /// Builds the small grey copy, about `focal` pixels per radian.
        func makeGrey(focal: Double) {
            let k = max(1, Int((fx / focal).rounded(.down)))
            gw = w / k
            gh = h / k
            grey = [Float](repeating: 0, count: gw * gh)
            let inv = 1 / Float(k * k)
            for y in 0..<gh {
                for x in 0..<gw {
                    var sum: Float = 0
                    for dy in 0..<k {
                        let row = rgba + ((y * k + dy) * w + x * k) * 4
                        for dx in 0..<k {
                            let p = row + dx * 4
                            sum += 0.299 * Float(p[0]) + 0.587 * Float(p[1]) + 0.114 * Float(p[2])
                        }
                    }
                    grey[y * gw + x] = sum * inv
                }
            }
            let s = 1 / Double(k)
            gfx = fx * s
            gfy = fy * s
            gcx = (cx + 0.5) * s - 0.5
            gcy = (cy + 0.5) * s - 0.5
        }
    }

    // MARK: - Fine-tuning directions

    /// Patch size (pixels) and how much of the sky it covers (radians across).
    private static let patch = 192
    private static let patchFocal = Double(patch / 2) / tan(15.0 * .pi / 180)

    private struct Pair { var i: Int; var j: Int }
    private struct Measurement {
        var i: Int, j: Int
        var right: SIMD3<Double>, up: SIMD3<Double>
        /// Shift (patch pixels) that moves photo j's content onto photo i's.
        var shift: SIMD2<Double>
        var score: Double
    }

    private static func refine(_ sources: [Source], report: inout Report, progress: Progress) {
        progress(0, NSLocalizedString("Lining photos up", comment: ""))
        let startRotations = sources.map(\.rotation)
        for s in sources { s.makeGrey(focal: patchFocal) }
        // Candidate pairs: photos whose centres are close enough that they may overlap.
        var pairs: [Pair] = []
        for i in 0..<sources.count {
            for j in (i + 1)..<sources.count {
                let angle = acos(max(-1, min(1, simd_dot(sources[i].centre, sources[j].centre))))
                if angle < 0.9 * (sources[i].radius + sources[j].radius) { pairs.append(Pair(i: i, j: j)) }
            }
        }
        guard !pairs.isEmpty else { return }

        let rounds = 3
        var first: [Measurement] = []
        var last: [Measurement] = []
        for round in 0...rounds {
            progress(Double(round) / Double(rounds + 1), String(format: NSLocalizedString("Lining photos up (round %lld of %lld)", comment: ""), round + 1, rounds + 1))
            // The first round searches up to about ±4°; after that what's left is small.
            let found = measure(sources, pairs: pairs, reach: round == 0 ? 12 : 4)
            if round == 0 {
                first = found
                report.pairsMeasured = found.count
            }
            last = found
            if round == rounds || found.count < 1 { break }
            let (corrections, used) = solve(found, count: sources.count)
            report.pairsUsed = used
            for (k, w) in corrections.enumerated() where k > 0 {
                sources[k].rotation = exp(w) * sources[k].rotation
            }
        }
        // Compare like with like: the pairs measured in both the first and last rounds.
        let before = Dictionary(first.map { ("\($0.i)-\($0.j)", $0) }, uniquingKeysWith: { a, _ in a })
        var b: [Double] = [], a: [Double] = []
        for m in last {
            guard let m0 = before["\(m.i)-\(m.j)"] else { continue }
            b.append(simd_length(m0.shift) / patchFocal * 180 / .pi)
            a.append(simd_length(m.shift) / patchFocal * 180 / .pi)
        }
        guard !b.isEmpty else { return }
        report.misalignmentBefore = median(b)
        report.misalignmentAfter = median(a)
        report.refinementKept = report.misalignmentAfter <= report.misalignmentBefore * 1.05 && a.count >= max(1, b.count / 2)
        // How far any photo was turned, for the report.
        for (s, r0) in zip(sources, startRotations) {
            let d = s.rotation * r0.transpose
            let angle = acos(max(-1, min(1, (d[0][0] + d[1][1] + d[2][2] - 1) / 2))) * 180 / .pi
            report.largestCorrection = max(report.largestCorrection, angle)
        }
    }

    /// Measures every pair that really overlaps and has enough detail to line up.
    private static func measure(_ sources: [Source], pairs: [Pair], reach: Int) -> [Measurement] {
        var results = [Measurement?](repeating: nil, count: pairs.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: pairs.count) { n in
            let p = pairs[n]
            let m = measurePair(sources[p.i], sources[p.j], i: p.i, j: p.j, reach: reach)
            lock.lock(); results[n] = m; lock.unlock()
        }
        return results.compactMap { $0 }
    }

    private static func basis(_ c: SIMD3<Double>) -> (SIMD3<Double>, SIMD3<Double>) {
        var r = simd_cross(c, SIMD3<Double>(0, 1, 0))
        if simd_length(r) < 0.2 { r = simd_cross(c, SIMD3<Double>(1, 0, 0)) }
        r = simd_normalize(r)
        let u = simd_cross(r, c)
        return (r, u)
    }

    private static func measurePair(_ si: Source, _ sj: Source, i: Int, j: Int, reach: Int) -> Measurement? {
        let c = simd_normalize(si.centre + sj.centre)
        let (r, u) = basis(c)
        let P = patch
        let (pi, mi) = renderPatch(si, c: c, r: r, u: u, size: P, focal: patchFocal)
        let (pj, mj) = renderPatch(sj, c: c, r: r, u: u, size: P, focal: patchFocal)
        var both = 0
        for k in 0..<(P * P) where mi[k] && mj[k] { both += 1 }
        guard both > P * P / 8 else { return nil }

        // Coarse search on half-size patches, then fine search, then sub-pixel.
        let (hi, hmi) = halve(pi, mi, P)
        let (hj, hmj) = halve(pj, mj, P)
        let h = P / 2
        var best = (score: -2.0, x: 0, y: 0)
        for sy in -reach...reach {
            for sx in -reach...reach {
                let s = ncc(hi, hmi, hj, hmj, size: h, sx: sx, sy: sy, minCount: h * h / 10)
                if s > best.score { best = (s, sx, sy) }
            }
        }
        // A best match at the very edge of the search means the real shift lies beyond it.
        guard best.score > 0.3, abs(best.x) < reach, abs(best.y) < reach else { return nil }
        var fine = (score: -2.0, x: 0, y: 0)
        var grid = [Int: Double]()
        for sy in (2 * best.y - 2)...(2 * best.y + 2) {
            for sx in (2 * best.x - 2)...(2 * best.x + 2) {
                let s = ncc(pi, mi, pj, mj, size: P, sx: sx, sy: sy, minCount: P * P / 10)
                grid[sy * 1000 + sx] = s
                if s > fine.score { fine = (s, sx, sy) }
            }
        }
        guard fine.score > 0.6 else { return nil }
        // Enough detail? A plain wall gives a high score for any small shift.
        guard detail(pi, mi, mj, P) > 3 else { return nil }
        func at(_ x: Int, _ y: Int) -> Double {
            grid[y * 1000 + x] ?? ncc(pi, mi, pj, mj, size: P, sx: x, sy: y, minCount: P * P / 10)
        }
        func vertex(_ a: Double, _ b: Double, _ c: Double) -> Double {
            let d = a - 2 * b + c
            return abs(d) < 1e-9 ? 0 : max(-0.5, min(0.5, 0.5 * (a - c) / d))
        }
        let dx = vertex(at(fine.x - 1, fine.y), fine.score, at(fine.x + 1, fine.y))
        let dy = vertex(at(fine.x, fine.y - 1), fine.score, at(fine.x, fine.y + 1))
        return Measurement(i: i, j: j, right: r, up: u,
                           shift: SIMD2(Double(fine.x) + dx, Double(fine.y) + dy), score: fine.score)
    }

    /// The photo as seen on a flat patch facing `c` (a = right along r, b = down along -u).
    private static func renderPatch(_ s: Source, c: SIMD3<Double>, r: SIMD3<Double>, u: SIMD3<Double>,
                                    size: Int, focal: Double) -> ([Float], [Bool]) {
        var values = [Float](repeating: 0, count: size * size)
        var mask = [Bool](repeating: false, count: size * size)
        let rt = s.rotation.transpose
        let half = Double(size) / 2
        s.grey.withUnsafeBufferPointer { g in
            for b in 0..<size {
                for a in 0..<size {
                    let d = c + ((Double(a) - half + 0.5) / focal) * r - ((Double(b) - half + 0.5) / focal) * u
                    let cam = rt * d
                    let z = -cam.z
                    guard z > 1e-6 else { continue }
                    let x = s.gcx + s.gfx * cam.x / z
                    let y = s.gcy - s.gfy * cam.y / z
                    guard x >= 1, y >= 1, x < Double(s.gw - 2), y < Double(s.gh - 2) else { continue }
                    let x0 = Int(x), y0 = Int(y)
                    let fx = Float(x - Double(x0)), fy = Float(y - Double(y0))
                    let p = y0 * s.gw + x0
                    let top = g[p] * (1 - fx) + g[p + 1] * fx
                    let bottom = g[p + s.gw] * (1 - fx) + g[p + s.gw + 1] * fx
                    values[b * size + a] = top * (1 - fy) + bottom * fy
                    mask[b * size + a] = true
                }
            }
        }
        return (values, mask)
    }

    private static func halve(_ v: [Float], _ m: [Bool], _ size: Int) -> ([Float], [Bool]) {
        let h = size / 2
        var out = [Float](repeating: 0, count: h * h)
        var mask = [Bool](repeating: false, count: h * h)
        for y in 0..<h {
            for x in 0..<h {
                let p = 2 * y * size + 2 * x
                guard m[p], m[p + 1], m[p + size], m[p + size + 1] else { continue }
                out[y * h + x] = (v[p] + v[p + 1] + v[p + size] + v[p + size + 1]) / 4
                mask[y * h + x] = true
            }
        }
        return (out, mask)
    }

    /// Normalised cross-correlation of patch i with patch j moved by (sx, sy).
    private static func ncc(_ vi: [Float], _ mi: [Bool], _ vj: [Float], _ mj: [Bool],
                            size: Int, sx: Int, sy: Int, minCount: Int) -> Double {
        var n = 0
        var si = 0.0, sj = 0.0, sii = 0.0, sjj = 0.0, sij = 0.0
        let y0 = max(0, sy), y1 = min(size, size + sy)
        let x0 = max(0, sx), x1 = min(size, size + sx)
        guard y0 < y1, x0 < x1 else { return -2 }
        for y in y0..<y1 {
            let rowI = y * size, rowJ = (y - sy) * size - sx
            for x in x0..<x1 {
                let p = rowI + x, q = rowJ + x
                guard mi[p], mj[q] else { continue }
                let a = Double(vi[p]), b = Double(vj[q])
                n += 1
                si += a; sj += b; sii += a * a; sjj += b * b; sij += a * b
            }
        }
        guard n >= minCount else { return -2 }
        let N = Double(n)
        let cov = sij - si * sj / N
        let vi2 = sii - si * si / N, vj2 = sjj - sj * sj / N
        guard vi2 > 1e-6, vj2 > 1e-6 else { return -2 }
        return cov / sqrt(vi2 * vj2)
    }

    /// Standard deviation of the overlap in patch i: how much there is to line up on.
    private static func detail(_ v: [Float], _ mi: [Bool], _ mj: [Bool], _ size: Int) -> Double {
        var n = 0.0, s = 0.0, ss = 0.0
        for k in 0..<(size * size) where mi[k] && mj[k] {
            let a = Double(v[k]); n += 1; s += a; ss += a * a
        }
        guard n > 0 else { return 0 }
        return sqrt(max(0, ss / n - (s / n) * (s / n)))
    }

    /// One small rotation per photo (photo 0 stays put) that best explains the measured shifts.
    ///
    /// Turning photo j by a small rotation w (applied in world space) moves its content on the patch by
    /// (-f w·up, -f w·right) pixels. So each pair gives two equations:
    ///   (w_j - w_i)·up = -shift.x / f   and   (w_j - w_i)·right = -shift.y / f.
    /// Pairs that disagree badly with the rest are dropped and the rest solved again.
    private static func solve(_ ms: [Measurement], count: Int) -> ([SIMD3<Double>], Int) {
        var use = [Bool](repeating: true, count: ms.count)
        var result = [SIMD3<Double>](repeating: .zero, count: count)
        for pass in 0..<2 {
            let n = 3 * count
            var A = [Double](repeating: 0, count: n * n)
            var g = [Double](repeating: 0, count: n)
            func add(_ i: Int, _ j: Int, _ a: SIMD3<Double>, _ value: Double, _ weight: Double) {
                for p in 0..<3 {
                    for q in 0..<3 {
                        let v = a[p] * a[q] * weight
                        A[(3 * i + p) * n + 3 * i + q] += v
                        A[(3 * j + p) * n + 3 * j + q] += v
                        A[(3 * i + p) * n + 3 * j + q] -= v
                        A[(3 * j + p) * n + 3 * i + q] -= v
                    }
                    g[3 * j + p] += a[p] * value * weight
                    g[3 * i + p] -= a[p] * value * weight
                }
            }
            for (k, m) in ms.enumerated() where use[k] {
                let w = m.score * m.score
                add(m.i, m.j, m.up, -m.shift.x / patchFocal, w)
                add(m.i, m.j, m.right, -m.shift.y / patchFocal, w)
            }
            // Keep photo 0 fixed, and gently hold everything else where ARKit put it where nothing says otherwise.
            for k in 0..<n { A[k * n + k] += k < 3 ? 1e6 : 1e-3 }
            guard let x = solveLinear(A, g, n) else { return (result, 0) }
            for k in 0..<count {
                var w = SIMD3<Double>(x[3 * k], x[3 * k + 1], x[3 * k + 2])
                let angle = simd_length(w)
                let limit = 3.0 * .pi / 180                       // never more than 3° in one round
                if angle > limit { w *= limit / angle }
                result[k] = w
            }
            guard pass == 0 else { break }
            // Residual of each pair, in patch pixels.
            var residuals: [Double] = []
            for m in ms {
                let d = result[m.j] - result[m.i]
                let ex = -simd_dot(d, m.up) * patchFocal - m.shift.x
                let ey = -simd_dot(d, m.right) * patchFocal - m.shift.y
                residuals.append((ex * ex + ey * ey).squareRoot())
            }
            let limit = max(1.5, 3 * median(residuals))
            var dropped = 0
            for k in 0..<ms.count where residuals[k] > limit { use[k] = false; dropped += 1 }
            if dropped == 0 { break }
        }
        return (result, use.filter { $0 }.count)
    }

    /// Rotation matrix for a small rotation vector (axis × angle).
    static func exp(_ w: SIMD3<Double>) -> simd_double3x3 {
        let angle = simd_length(w)
        guard angle > 1e-12 else { return matrix_identity_double3x3 }
        let k = w / angle
        let K = simd_double3x3(rows: [SIMD3<Double>(0, -k.z, k.y), SIMD3<Double>(k.z, 0, -k.x), SIMD3<Double>(-k.y, k.x, 0)])
        return matrix_identity_double3x3 + sin(angle) * K + (1 - cos(angle)) * (K * K)
    }

    /// Gaussian elimination with partial pivoting; A is n×n, row-major.
    static func solveLinear(_ A0: [Double], _ b0: [Double], _ n: Int) -> [Double]? {
        var A = A0, b = b0
        for col in 0..<n {
            var pivot = col
            for row in (col + 1)..<max(col + 1, n) where abs(A[row * n + col]) > abs(A[pivot * n + col]) { pivot = row }
            guard abs(A[pivot * n + col]) > 1e-15 else { return nil }
            if pivot != col {
                for k in 0..<n { A.swapAt(col * n + k, pivot * n + k) }
                b.swapAt(col, pivot)
            }
            let inv = 1 / A[col * n + col]
            for row in (col + 1)..<max(col + 1, n) {
                let f = A[row * n + col] * inv
                guard f != 0 else { continue }
                for k in col..<n { A[row * n + k] -= f * A[col * n + k] }
                b[row] -= f * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var s = b[row]
            for k in (row + 1)..<max(row + 1, n) { s -= A[row * n + k] * x[k] }
            x[row] = s / A[row * n + row]
        }
        return x
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    // MARK: - Brightness

    /// One gain per photo and colour channel, so that photos agree where they overlap (the method of Brown and
    /// Lowe, as used by OpenCV): differences in overlaps are weighed against keeping gains near 1.
    /// Samples brighter than `brightLimit` (0-255, any channel) are left out; 256 keeps everything.
    private static func gainCompensation(_ sources: [Source], brightLimit: Double) -> [SIMD3<Float>] {
        let n = sources.count
        let W = 720, H = 360
        // Mean colour of photo i where it overlaps photo j, and how many samples.
        var sum = [SIMD3<Double>](repeating: .zero, count: n * n)
        var count = [Double](repeating: 0, count: n * n)
        let rts = sources.map { $0.rotation.transpose }
        for y in 0..<H {
            let lat = Double.pi / 2 - (Double(y) + 0.5) / Double(H) * .pi
            for x in 0..<W {
                let lon = (Double(x) + 0.5) / Double(W) * 2 * .pi - .pi
                let d = SIMD3<Double>(cos(lat) * sin(lon), sin(lat), -cos(lat) * cos(lon))
                var seen: [(Int, SIMD3<Double>)] = []
                for (k, s) in sources.enumerated() {
                    guard simd_dot(d, s.centre) > cos(s.radius) else { continue }
                    guard let c = sample(s, rts[k], d, edge: 0.1) else { continue }
                    if brightLimit < 256 && max(c.x, c.y, c.z) >= brightLimit { continue }
                    seen.append((k, c))
                }
                guard seen.count > 1 else { continue }
                for (a, ca) in seen {
                    for (b, _) in seen where b != a {
                        sum[a * n + b] += ca
                        count[a * n + b] += 1
                    }
                }
            }
        }
        let sigmaN = 10.0, sigmaG = 0.1
        var gains = [SIMD3<Float>](repeating: SIMD3<Float>(1, 1, 1), count: n)
        for ch in 0..<3 {
            var A = [Double](repeating: 0, count: n * n)
            var b = [Double](repeating: 0, count: n)
            for i in 0..<n {
                var total = 0.0
                for j in 0..<n where j != i && count[i * n + j] > 0 {
                    let N = count[i * n + j]
                    let Iij = sum[i * n + j][ch] / N
                    let Iji = sum[j * n + i][ch] / count[j * n + i]
                    A[i * n + i] += N * (Iij * Iij / (sigmaN * sigmaN) + 1 / (sigmaG * sigmaG))
                    A[i * n + j] -= N * Iij * Iji / (sigmaN * sigmaN)
                    b[i] += N / (sigmaG * sigmaG)
                    total += N
                }
                if total == 0 { A[i * n + i] = 1; b[i] = 1 }
            }
            guard let g = solveLinear(A, b, n) else { continue }
            for i in 0..<n { gains[i][ch] = Float(max(0.5, min(2, g[i]))) }
        }
        return gains
    }

    /// Colour of photo s in direction d, or nil when outside it (or within `edge` of its border, as a fraction).
    private static func sample(_ s: Source, _ rt: simd_double3x3, _ d: SIMD3<Double>, edge: Double) -> SIMD3<Double>? {
        let cam = rt * d
        let z = -cam.z
        guard z > 1e-6 else { return nil }
        let x = s.cx + s.fx * cam.x / z
        let y = s.cy - s.fy * cam.y / z
        let mx = Double(s.w) * edge, my = Double(s.h) * edge
        guard x >= mx, y >= my, x < Double(s.w - 1) - mx, y < Double(s.h - 1) - my else { return nil }
        let p = s.rgba + (Int(y) * s.w + Int(x)) * 4
        return SIMD3<Double>(Double(p[0]), Double(p[1]), Double(p[2]))
    }

    // MARK: - Painting

    /// Fills `pixels` (RGBA, alpha 255 where some photo was seen, 0 elsewhere). Returns how many pixels were seen.
    private static func composite(_ sources: [Source], into pixels: UnsafeMutablePointer<UInt8>, width W: Int, height H: Int,
                                  yaw0: Double, power: Int, progress: (Double) -> Void) -> Int {
        let tile = 64
        let tilesX = W / tile + (W % tile == 0 ? 0 : 1)
        let tilesY = H / tile + (H % tile == 0 ? 0 : 1)
        // Directions per column and per row, worked out once.
        var sinLon = [Float](repeating: 0, count: W), cosLon = [Float](repeating: 0, count: W)
        for x in 0..<W {
            let lon = (Double(x) + 0.5) / Double(W) * 2 * .pi - .pi + yaw0
            sinLon[x] = Float(sin(lon)); cosLon[x] = Float(cos(lon))
        }
        var sinLat = [Float](repeating: 0, count: H), cosLat = [Float](repeating: 0, count: H)
        for y in 0..<H {
            let lat = Double.pi / 2 - (Double(y) + 0.5) / Double(H) * .pi
            sinLat[y] = Float(sin(lat)); cosLat[y] = Float(cos(lat))
        }
        let cams: [Cam] = sources.map { s in
            let rt = s.rotation.transpose
            func f3(_ v: SIMD3<Double>) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }
            let f = simd_float3x3(columns: (f3(rt.columns.0), f3(rt.columns.1), f3(rt.columns.2)))
            return Cam(rt: f, fx: Float(s.fx), fy: Float(s.fy), cx: Float(s.cx), cy: Float(s.cy),
                       hw: Float(s.w - 1) / 2, hh: Float(s.h - 1) / 2, w: s.w, h: s.h, gain: s.gain,
                       rgba: s.rgba, centre: s.centre, radius: s.radius)
        }
        let grid = Grid(width: W, height: H, tile: tile, yaw0: yaw0, power: power,
                        sinLon: sinLon, cosLon: cosLon, sinLat: sinLat, cosLat: cosLat)
        let lock = NSLock()
        var done = 0
        var covered = 0
        DispatchQueue.concurrentPerform(iterations: tilesY) { ty in
            var seen = 0
            for tx in 0..<tilesX {
                seen += paintTile(tx: tx, ty: ty, grid: grid, cams: cams, pixels: pixels)
            }
            lock.lock()
            covered += seen
            done += 1
            if done % 8 == 0 { progress(Double(done) / Double(tilesY)) }
            lock.unlock()
        }
        return covered
    }

    private struct Cam {
        var rt: simd_float3x3
        var fx: Float, fy: Float, cx: Float, cy: Float
        var hw: Float, hh: Float
        var w: Int, h: Int
        var gain: SIMD3<Float>
        var rgba: UnsafeMutablePointer<UInt8>
        var centre: SIMD3<Double>
        var radius: Double
    }

    private struct Grid {
        var width: Int, height: Int, tile: Int
        var yaw0: Double
        var power: Int
        var sinLon: [Float], cosLon: [Float], sinLat: [Float], cosLat: [Float]
    }

    /// Paints one tile of the panorama; returns how many of its pixels some photo saw.
    private static func paintTile(tx: Int, ty: Int, grid: Grid, cams: [Cam], pixels: UnsafeMutablePointer<UInt8>) -> Int {
        let W = grid.width, H = grid.height, tile = grid.tile
        let x0 = tx * tile, y0 = ty * tile
        let x1 = min(W, x0 + tile), y1 = min(H, y0 + tile)
        let lonC: Double = (Double(x0 + x1) / 2) / Double(W) * 2 * Double.pi - Double.pi + grid.yaw0
        let latC: Double = Double.pi / 2 - (Double(y0 + y1) / 2) / Double(H) * Double.pi
        let dc = SIMD3<Double>(cos(latC) * sin(lonC), sin(latC), -cos(latC) * cos(lonC))
        let spanLon: Double = Double(tile) / Double(W) * 2 * Double.pi
        let spanLat: Double = Double(tile) / Double(H) * Double.pi
        let tileRadius: Double = 0.5 * (spanLon * spanLon + spanLat * spanLat).squareRoot()
        let near = cams.filter { cam in
            acos(max(-1, min(1, simd_dot(dc, cam.centre)))) <= cam.radius + tileRadius
        }
        var seen = 0
        for y in y0..<y1 {
            let cl = grid.cosLat[y], sl = grid.sinLat[y]
            for x in x0..<x1 {
                let d = SIMD3<Float>(cl * grid.sinLon[x], sl, -cl * grid.cosLon[x])
                var acc = SIMD3<Float>(repeating: 0)
                var wsum: Float = 0
                for cam in near {
                    if let hit = sample(cam, d, power: grid.power) {
                        acc += hit.0 * hit.1
                        wsum += hit.1
                    }
                }
                let o = pixels + (y * W + x) * 4
                if wsum > 0 {
                    let c = acc / wsum
                    o[0] = byte(c.x); o[1] = byte(c.y); o[2] = byte(c.z); o[3] = 255
                    seen += 1
                } else {
                    o[0] = 0; o[1] = 0; o[2] = 0; o[3] = 0
                }
            }
        }
        return seen
    }

    @inline(__always) private static func byte(_ v: Float) -> UInt8 { UInt8(max(0, min(255, v)).rounded()) }

    /// Colour (with the photo's gain) and blend weight of one photo in direction d, or nil if it doesn't see it.
    @inline(__always) private static func sample(_ cam: Cam, _ d: SIMD3<Float>, power: Int) -> (SIMD3<Float>, Float)? {
        let c = cam.rt * d
        let z = -c.z
        guard z > 1e-6 else { return nil }
        let u: Float = cam.cx + cam.fx * c.x / z
        let v: Float = cam.cy - cam.fy * c.y / z
        guard u >= 0, v >= 0, u < Float(cam.w - 1), v < Float(cam.h - 1) else { return nil }
        let nx: Float = (u - cam.hw) / cam.hw
        let ny: Float = (v - cam.hh) / cam.hh
        let t: Float = (1 - nx * nx) * (1 - ny * ny)
        guard t > 0 else { return nil }
        var weight: Float = 1
        for _ in 0..<power { weight *= t }
        let ix = Int(u), iy = Int(v)
        let fx: Float = u - Float(ix), fy: Float = v - Float(iy)
        let p = cam.rgba + (iy * cam.w + ix) * 4
        let q = p + cam.w * 4
        let w00: Float = (1 - fx) * (1 - fy), w10: Float = fx * (1 - fy)
        let w01: Float = (1 - fx) * fy, w11: Float = fx * fy
        let r: Float = Float(p[0]) * w00 + Float(p[4]) * w10 + Float(q[0]) * w01 + Float(q[4]) * w11
        let g: Float = Float(p[1]) * w00 + Float(p[5]) * w10 + Float(q[1]) * w01 + Float(q[5]) * w11
        let b: Float = Float(p[2]) * w00 + Float(p[6]) * w10 + Float(q[2]) * w01 + Float(q[6]) * w11
        return (SIMD3<Float>(r, g, b) * cam.gain, weight)
    }

    /// Gives every unseen pixel the colour of the nearest seen area: averaged at low resolution, spread outward
    /// level by level (push-pull), then sampled smoothly.
    private static func fillGaps(_ pixels: UnsafeMutablePointer<UInt8>, width W: Int, height H: Int) {
        var lw = min(W, 512), lh = lw / 2
        let cell = W / lw
        lw = W / cell; lh = H / cell
        var colour = [SIMD3<Float>](repeating: .zero, count: lw * lh)
        var weight = [Float](repeating: 0, count: lw * lh)
        for y in 0..<(lh * cell) {
            for x in 0..<(lw * cell) {
                let p = pixels + (y * W + x) * 4
                guard p[3] > 0 else { continue }
                let k = (y / cell) * lw + x / cell
                colour[k] += SIMD3<Float>(Float(p[0]), Float(p[1]), Float(p[2]))
                weight[k] += 1
            }
        }
        // Pyramid of averages.
        var levels: [(c: [SIMD3<Float>], w: [Float], width: Int, height: Int)] = [(colour, weight, lw, lh)]
        while levels.last!.width > 2 && levels.last!.height > 1 {
            let prev = levels.last!
            let nw = prev.width / 2, nh = max(1, prev.height / 2)
            var c = [SIMD3<Float>](repeating: .zero, count: nw * nh)
            var w = [Float](repeating: 0, count: nw * nh)
            for y in 0..<nh {
                for x in 0..<nw {
                    for dy in 0..<2 where 2 * y + dy < prev.height {
                        for dx in 0..<2 {
                            let k = (2 * y + dy) * prev.width + 2 * x + dx
                            c[y * nw + x] += prev.c[k]
                            w[y * nw + x] += prev.w[k]
                        }
                    }
                }
            }
            levels.append((c, w, nw, nh))
        }
        // Down again: empty cells take the coarser level's colour.
        var filled = levels.last!.c.enumerated().map { k, c in levels.last!.w[k] > 0 ? c / levels.last!.w[k] : SIMD3<Float>(repeating: 0) }
        for li in stride(from: levels.count - 2, through: 0, by: -1) {
            let L = levels[li], coarse = levels[li + 1]
            var next = [SIMD3<Float>](repeating: .zero, count: L.width * L.height)
            for y in 0..<L.height {
                for x in 0..<L.width {
                    let k = y * L.width + x
                    if L.w[k] > 0 {
                        next[k] = L.c[k] / L.w[k]
                    } else {
                        let cx = min(coarse.width - 1, x / 2), cy = min(coarse.height - 1, y / 2)
                        next[k] = filled[cy * coarse.width + cx]
                    }
                }
            }
            filled = next
        }
        // Unseen pixels: smooth sample of the filled low-resolution picture.
        DispatchQueue.concurrentPerform(iterations: H) { y in
            let fy = max(0, min(Float(lh - 1), (Float(y) + 0.5) / Float(cell) - 0.5))
            let y0 = Int(fy), y1 = min(lh - 1, y0 + 1), ty = fy - Float(y0)
            for x in 0..<W {
                let p = pixels + (y * W + x) * 4
                guard p[3] == 0 else { continue }
                let fx = max(0, min(Float(lw - 1), (Float(x) + 0.5) / Float(cell) - 0.5))
                let x0 = Int(fx), x1 = min(lw - 1, x0 + 1), tx = fx - Float(x0)
                let top: SIMD3<Float> = filled[y0 * lw + x0] * (1 - tx) + filled[y0 * lw + x1] * tx
                let bottom: SIMD3<Float> = filled[y1 * lw + x0] * (1 - tx) + filled[y1 * lw + x1] * tx
                let c: SIMD3<Float> = top * (1 - ty) + bottom * ty
                p[0] = byte(c.x); p[1] = byte(c.y); p[2] = byte(c.z)
                p[3] = 255
            }
        }
    }

    private static func makeImage(_ pixels: UnsafeMutablePointer<UInt8>, width W: Int, height H: Int) -> CGImage? {
        let data = Data(bytes: pixels, count: W * H * 4) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    // MARK: - Bright windows (plan C1)

    /// A photo needs a darker copy when more than this share of it is clipped (luma at or above `clipLevel`).
    static let brightClipShare = 0.08
    /// Luma (0-255, full range) counted as clipped.
    static let clipLevel: UInt8 = 250
    /// Where the normal photo's brightest channel passes this (0-1), the dark photo starts to take over; fully
    /// at `fuseFull`.
    static let fuseStart = 0.85
    static let fuseFull = 0.95
    /// Width of the box blur that smooths the take-over weights, in pixels of the full-size photo.
    static let fuseBlurFullSize = 15
    /// Highlight curve: identity up to `toneKnee` (0-1, as stored), then a log-shaped roll-off with no kink that
    /// reaches white at `toneCeiling` times the normal photo's white (2 stops, what the capture aims for).
    static let toneKnee = 0.80
    static let toneCeiling = 4.0
    /// Two photos of one pose must agree at least this well (correlation of their mid-tones), or the phone moved
    /// between them and the dark one is not used.
    static let fuseMinCorrelation = 0.85

    /// Share of the samples (every `step`-th pixel in both directions) of an 8-bit luma plane that are at or above
    /// `level`. The capture calls it on the camera's luma plane; the test on its rendered photos.
    static func clippedFraction(_ base: UnsafePointer<UInt8>, width: Int, height: Int, rowBytes: Int,
                                step: Int = 8, level: UInt8 = clipLevel) -> Double {
        let s = max(1, step)
        var total = 0, clipped = 0
        var y = s / 2
        while y < height {
            let row = base + y * rowBytes
            var x = s / 2
            while x < width {
                total += 1
                if row[x] >= level { clipped += 1 }
                x += s
            }
            y += s
        }
        return total > 0 ? Double(clipped) / Double(total) : 0
    }

    /// Stored value (0-255) → linear light (0-1). A plain 2.2 gamma: close enough to sRGB for blending.
    private static let linearTable: [Float] = (0..<256).map { Float(pow(Double($0) / 255, 2.2)) }

    private static func encode(_ linear: Float) -> UInt8 {
        let v = Double(max(0, min(1, linear)))
        return UInt8((pow(v, 1 / 2.2) * 255).rounded())
    }

    private static var toneKneeLinear: Double { pow(toneKnee, 2.2) }
    /// The first stored value the curve changes (values below it pass through untouched).
    static var toneKneeByte: Int { Int((toneKnee * 255).rounded(.up)) }

    /// The roll-off's shape: log(1 + a t) / log(1 + a), with `a` chosen so the slope at the knee is 1.
    private static let toneShape: Double = {
        let k = pow(toneKnee, 2.2)
        let slope = (toneCeiling - k) / (1 - k)        // a / log(1 + a) must equal this
        var lo = 1e-6, hi = 1e6
        for _ in 0..<200 {
            let a = (lo * hi).squareRoot()
            if a / log(1 + a) < slope { lo = a } else { hi = a }
        }
        return (lo * hi).squareRoot()
    }()

    /// Linear light (normal photo's white = 1, up to `toneCeiling`) → linear light 0-1.
    static func toneCurve(_ x: Double) -> Double {
        let k = toneKneeLinear
        guard x > k else { return max(0, x) }
        let t = min(1, (x - k) / (toneCeiling - k))
        let a = toneShape
        return k + (1 - k) * log(1 + a * t) / log(1 + a)
    }

    /// The curve on stored values, for photos without a dark copy (clipped white becomes the curve's value of 1).
    private static let toneTable: [UInt8] = (0..<256).map { (v: Int) -> UInt8 in
        if v < toneKneeByte { return UInt8(v) }
        let light = Double(linearTable[v])
        return encode(Float(toneCurve(light)))
    }

    private static func applyToneCurve(_ s: Source) {
        let n = s.w * s.h
        for k in 0..<n {
            let p = s.rgba + k * 4
            p[0] = toneTable[Int(p[0])]
            p[1] = toneTable[Int(p[1])]
            p[2] = toneTable[Int(p[2])]
        }
    }

    /// Fuses `source` with its dark copy in place. Returns false (and leaves `source` as it was) when the dark photo
    /// isn't usable: less than 1.5 times darker, or it doesn't line up with the normal one.
    static func fuseDark(_ source: Source, dark: Source, fullWidth: Int, storedRatio: Double?) -> Bool {
        let w = source.w, h = source.h
        let lin = linearTable
        // 1. The real exposure ratio, from mid-tones both photos hold well, and whether they line up.
        var ratios: [Float] = []
        var sn = 0.0, sd = 0.0, snn = 0.0, sdd = 0.0, snd = 0.0
        let low = UInt8(0.2 * 255), high = UInt8(0.8 * 255)
        for y in stride(from: 1, to: h, by: 3) {
            for x in stride(from: 1, to: w, by: 3) {
                let p = source.rgba + (y * w + x) * 4
                let q = dark.rgba + (y * w + x) * 4
                let top = max(p[0], p[1], p[2])
                guard top >= low, top <= high, q[1] >= 8 else { continue }
                let a = Double(lin[Int(p[1])])
                let b = Double(lin[Int(q[1])])
                ratios.append(Float(a / b))
                sn += a; sd += b; snn += a * a; sdd += b * b; snd += a * b
            }
        }
        var ratio = storedRatio ?? toneCeiling
        if ratios.count >= 100 {
            let m = Double(ratios.count)
            let cov = snd - sn * sd / m
            let vn = snn - sn * sn / m, vd = sdd - sd * sd / m
            if vn > 1e-9 && vd > 1e-9 && cov / (vn * vd).squareRoot() < fuseMinCorrelation { return false }
            ratios.sort()
            ratio = Double(ratios[ratios.count / 2])
        }
        guard ratio >= 1.5 else { return false }
        ratio = min(ratio, 16)

        // 2. Take-over weight: 0 below fuseStart, 1 above fuseFull, then smoothed.
        var weight = [Float](repeating: 0, count: w * h)
        var any = false
        let start = Float(fuseStart * 255), span = Float((fuseFull - fuseStart) * 255)
        for k in 0..<(w * h) {
            let p = source.rgba + k * 4
            let top = Float(max(p[0], p[1], p[2]))
            guard top > start else { continue }
            weight[k] = min(1, (top - start) / span)
            any = true
        }
        if any {
            let width = Double(fuseBlurFullSize) * Double(w) / Double(max(1, fullWidth))
            let radius = max(1, Int((width / 2).rounded()))
            boxBlur(&weight, w, h, radius: radius)
            // Doubled, so pixels at the edge of a clipped area still take the dark photo fully.
            for k in 0..<(w * h) { weight[k] = min(1, 2 * weight[k]) }
        }

        // 3. Blend in linear light, compress the highlights, store.
        let r = Float(ratio)
        for k in 0..<(w * h) {
            let p = source.rgba + k * 4
            let wk = weight[k]
            if wk <= 0 {
                p[0] = toneTable[Int(p[0])]; p[1] = toneTable[Int(p[1])]; p[2] = toneTable[Int(p[2])]
                continue
            }
            let q = dark.rgba + k * 4
            for c in 0..<3 {
                let normal: Float = lin[Int(p[c])]
                let darker: Float = lin[Int(q[c])] * r
                let mixed: Float = normal * (1 - wk) + darker * wk
                p[c] = encode(Float(toneCurve(Double(mixed))))
            }
        }
        source.fused = true
        return true
    }

    /// In-place separable box blur (radius in pixels; edges use the pixels that exist).
    private static func boxBlur(_ v: inout [Float], _ w: Int, _ h: Int, radius: Int) {
        guard radius > 0, w > 0, h > 0 else { return }
        var line = [Float](repeating: 0, count: max(w, h))
        var prefix = [Float](repeating: 0, count: max(w, h) + 1)
        for y in 0..<h {
            for x in 0..<w { line[x] = v[y * w + x] }
            for x in 0..<w { prefix[x + 1] = prefix[x] + line[x] }
            for x in 0..<w {
                let a = max(0, x - radius), b = min(w, x + radius + 1)
                v[y * w + x] = (prefix[b] - prefix[a]) / Float(b - a)
            }
        }
        for x in 0..<w {
            for y in 0..<h { line[y] = v[y * w + x] }
            for y in 0..<h { prefix[y + 1] = prefix[y] + line[y] }
            for y in 0..<h {
                let a = max(0, y - radius), b = min(h, y + radius + 1)
                v[y * w + x] = (prefix[b] - prefix[a]) / Float(b - a)
            }
        }
    }

    // MARK: - Floor patch (plan C2)

    /// Below this pitch (degrees) the floor is replaced. The photographer's feet, legs and shadow fall within
    /// about 20° of straight down in every layout, so the patch always covers this cap (see HANDOVER for why it
    /// isn't limited to uncovered areas). Off in Settings gives the real floor back after "Stitch again".
    static let floorPatchPitch = -70.0
    /// The ring the fill is made from: between this pitch and `floorPatchPitch`.
    static let floorRingPitch = -62.0
    /// Soft band above `floorPatchPitch` (degrees) where the patch fades into the photos; above it nothing changes.
    static let floorBandDegrees = 4.0
    /// The disc's colour (0-255).
    static let floorDiscColour = SIMD3<Float>(40, 40, 44)

    /// Covers the cap below `floorPatchPitch` of an equirectangular RGBA image (any yaw: the label's top faces the
    /// middle of the image). The cap and the ring around it are turned into a square seen from above (distance
    /// from straight down → radius, heading → angle), the cap is filled inward from the ring (push-pull), smoothed,
    /// and drawn back, fading out across `floorBandDegrees`. Rows above the band are not touched.
    static func applyFloorPatch(_ pixels: UnsafeMutablePointer<UInt8>, width W: Int, height H: Int,
                                mode: FloorPatch, label: CGImage?) {
        guard mode != .off, W >= 64, H >= 32 else { return }
        let ppr = Double(W) / (2 * Double.pi)                       // pixels per radian, same as the panorama
        let capR = (90 + floorPatchPitch) * Double.pi / 180
        let ringR = (90 + floorRingPitch) * Double.pi / 180
        let band = floorBandDegrees * Double.pi / 180
        let half = Int((ringR * ppr).rounded(.up)) + 2
        let S = 2 * half

        // 1. Seen from above: everything outside the cap is known, the cap is not.
        var colour = [SIMD3<Float>](repeating: .zero, count: S * S)
        var known = [Float](repeating: 0, count: S * S)
        for j in 0..<S {
            let py: Double = (Double(j) + 0.5 - Double(half)) / ppr
            for i in 0..<S {
                let px: Double = (Double(i) + 0.5 - Double(half)) / ppr
                let r: Double = (px * px + py * py).squareRoot()
                guard r >= capR else { continue }
                let lon: Double = atan2(px, -py)
                colour[j * S + i] = sampleEquirect(pixels, W, H, lon: lon, lat: r - Double.pi / 2)
                known[j * S + i] = 1
            }
        }

        // 2. Fill inward and smooth.
        var smooth = pushPull(colour, known, S)
        let blur = max(1, Int((band * ppr / 2).rounded()))
        for _ in 0..<2 { boxBlur3(&smooth, S, radius: blur) }

        // 3. The disc, drawn in the same square.
        let disc: [SIMD3<Float>] = mode == .disc ? discImage(size: S, radius: capR * ppr, label: label) : []

        // 4. Back into the panorama, row by row (distance from straight down depends only on the row).
        let limit = capR + band
        let fillImage = smooth
        let lons: [Double] = (0..<W).map { (Double($0) + 0.5) / Double(W) * 2 * Double.pi - Double.pi }
        let sinLon: [Double] = lons.map { sin($0) }
        let cosLon: [Double] = lons.map { cos($0) }
        DispatchQueue.concurrentPerform(iterations: H) { y in
            let lat: Double = Double.pi / 2 - (Double(y) + 0.5) / Double(H) * Double.pi
            let r: Double = lat + Double.pi / 2
            guard r < limit else { return }
            var a: Float = 1
            if r > capR {
                let t = Float((limit - r) / band)
                a = t * t * (3 - 2 * t)
            }
            // The disc's edge, smoothed over a pixel.
            let inDisc = Float(max(0, min(1, (capR - r) * ppr + 0.5)))
            for x in 0..<W {
                let fx: Double = r * sinLon[x] * ppr + Double(half) - 0.5
                let fy: Double = -r * cosLon[x] * ppr + Double(half) - 0.5
                var fill = bilinear(fillImage, S, fx, fy)
                if !disc.isEmpty && inDisc > 0 {
                    let d = bilinear(disc, S, fx, fy)
                    fill = fill * (1 - inDisc) + d * inDisc
                }
                let o = pixels + (y * W + x) * 4
                let orig = SIMD3<Float>(Float(o[0]), Float(o[1]), Float(o[2]))
                let c: SIMD3<Float> = orig * (1 - a) + fill * a
                o[0] = byte(c.x); o[1] = byte(c.y); o[2] = byte(c.z); o[3] = 255
            }
        }
    }

    /// Colour of an equirectangular image (longitude 0 in the middle) at (lon, lat), bilinear, wrapping across.
    private static func sampleEquirect(_ pixels: UnsafeMutablePointer<UInt8>, _ W: Int, _ H: Int,
                                       lon: Double, lat: Double) -> SIMD3<Float> {
        let fx: Double = (lon + Double.pi) / (2 * Double.pi) * Double(W) - 0.5
        let fy: Double = max(0, min(Double(H - 1), (Double.pi / 2 - lat) / Double.pi * Double(H) - 0.5))
        let x0f = floor(fx)
        let tx = Float(fx - x0f), ty = Float(fy - floor(fy))
        let x0 = ((Int(x0f) % W) + W) % W, x1 = (x0 + 1) % W
        let y0 = Int(fy), y1 = min(H - 1, y0 + 1)
        func at(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let p = pixels + (y * W + x) * 4
            return SIMD3<Float>(Float(p[0]), Float(p[1]), Float(p[2]))
        }
        let top: SIMD3<Float> = at(x0, y0) * (1 - tx) + at(x1, y0) * tx
        let bottom: SIMD3<Float> = at(x0, y1) * (1 - tx) + at(x1, y1) * tx
        return top * (1 - ty) + bottom * ty
    }

    /// Bilinear sample of a square S×S colour image, clamped at the edges.
    private static func bilinear(_ img: [SIMD3<Float>], _ S: Int, _ fx: Double, _ fy: Double) -> SIMD3<Float> {
        let x = max(0, min(Double(S - 1), fx)), y = max(0, min(Double(S - 1), fy))
        let x0 = Int(x), y0 = Int(y)
        let x1 = min(S - 1, x0 + 1), y1 = min(S - 1, y0 + 1)
        let tx = Float(x - Double(x0)), ty = Float(y - Double(y0))
        let top: SIMD3<Float> = img[y0 * S + x0] * (1 - tx) + img[y0 * S + x1] * tx
        let bottom: SIMD3<Float> = img[y1 * S + x0] * (1 - tx) + img[y1 * S + x1] * tx
        return top * (1 - ty) + bottom * ty
    }

    /// Fills unknown pixels (weight 0) of a square image from the known ones: a pyramid of averages is built
    /// (pull), then each level's empty pixels take the smoothly sampled coarser level (push). Known pixels keep
    /// their colour. The same idea as the texturer's gap fill.
    private static func pushPull(_ colour: [SIMD3<Float>], _ weight: [Float], _ S: Int) -> [SIMD3<Float>] {
        struct Level { var c: [SIMD3<Float>]; var w: [Float]; var n: Int }
        // Colours are stored premultiplied by weight.
        var levels: [Level] = [Level(c: zip(colour, weight).map { $0 * $1 }, w: weight, n: S)]
        while levels[levels.count - 1].n > 1 {
            let prev = levels[levels.count - 1]
            let n = (prev.n + 1) / 2
            var c = [SIMD3<Float>](repeating: .zero, count: n * n)
            var w = [Float](repeating: 0, count: n * n)
            for y in 0..<prev.n {
                for x in 0..<prev.n {
                    let k = (y / 2) * n + x / 2
                    c[k] += prev.c[y * prev.n + x]
                    w[k] += prev.w[y * prev.n + x]
                }
            }
            levels.append(Level(c: c, w: w, n: n))
        }
        let top = levels[levels.count - 1]
        var filled: [SIMD3<Float>] = top.w[0] > 0 ? [top.c[0] / top.w[0]] : [SIMD3<Float>(repeating: 128)]
        var fn = 1
        for li in stride(from: levels.count - 2, through: 0, by: -1) {
            let L = levels[li]
            var next = [SIMD3<Float>](repeating: .zero, count: L.n * L.n)
            for y in 0..<L.n {
                for x in 0..<L.n {
                    let k = y * L.n + x
                    let coarse = bilinear(filled, fn, (Double(x) + 0.5) / 2 - 0.5, (Double(y) + 0.5) / 2 - 0.5)
                    let wk = L.w[k]
                    if wk <= 0 {
                        next[k] = coarse
                    } else {
                        let own = L.c[k] / wk
                        let a = min(1, wk)
                        next[k] = own * a + coarse * (1 - a)
                    }
                }
            }
            filled = next
            fn = L.n
        }
        return filled
    }

    /// Box blur of a square colour image, separable, in place.
    private static func boxBlur3(_ img: inout [SIMD3<Float>], _ S: Int, radius: Int) {
        var line = [SIMD3<Float>](repeating: .zero, count: S)
        var prefix = [SIMD3<Float>](repeating: .zero, count: S + 1)
        for pass in 0..<2 {
            for a in 0..<S {
                for b in 0..<S { line[b] = pass == 0 ? img[a * S + b] : img[b * S + a] }
                for b in 0..<S { prefix[b + 1] = prefix[b] + line[b] }
                for b in 0..<S {
                    let lo = max(0, b - radius), hi = min(S, b + radius + 1)
                    let v: SIMD3<Float> = (prefix[hi] - prefix[lo]) / Float(hi - lo)
                    if pass == 0 { img[a * S + b] = v } else { img[b * S + a] = v }
                }
            }
        }
    }

    /// The disc for `FloorPatch.disc`, in the square seen from above: the disc colour with the label over it.
    private static func discImage(size S: Int, radius: Double, label: CGImage?) -> [SIMD3<Float>] {
        var out = [SIMD3<Float>](repeating: floorDiscColour, count: S * S)
        guard let label else { return out }
        // The label fills a square inside the disc, top toward the middle of the panorama.
        let side = max(8, Int(radius * 2 * 0.6))
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = rgba.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(label, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return out }
        let origin = S / 2 - side / 2
        for y in 0..<side {
            for x in 0..<side {
                let p = (y * side + x) * 4
                let alpha = Float(rgba[p + 3]) / 255
                guard alpha > 0 else { continue }
                let k = (origin + y) * S + origin + x
                guard k >= 0 && k < S * S else { continue }
                let c = SIMD3<Float>(Float(rgba[p]), Float(rgba[p + 1]), Float(rgba[p + 2]))   // premultiplied
                out[k] = out[k] * (1 - alpha) + c
            }
        }
        return out
    }

    // MARK: - Smaller copies (plan C3)

    /// Writes a copy of a saved panorama `width` pixels wide (height half), with the same 360 tags as `writeJPEG`,
    /// decoding the original at reduced size so the full image is never held in memory.
    static func writeResizedCopy(of url: URL, width: Int, to out: URL, quality: Double = 0.9) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw PanoramaError.unreadable(url.lastPathComponent) }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: false,
                                        kCGImageSourceThumbnailMaxPixelSize: width,
                                        kCGImageSourceShouldCacheImmediately: true]
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw PanoramaError.unreadable(url.lastPathComponent)
        }
        var image = small
        let w = max(2, width / 2 * 2), h = w / 2
        if small.width != w || small.height != h {
            // Make it exactly 2:1, which 360 viewers expect.
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw PanoramaError.writeFailed }
            ctx.interpolationQuality = .high
            ctx.draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let fixed = ctx.makeImage() else { throw PanoramaError.writeFailed }
            image = fixed
        }
        try writeJPEG(image, to: out, quality: quality)
    }

    // MARK: - Saving

    /// Saves as JPEG with the Google "GPano" tags that 360 viewers (Google Photos, Facebook, Kuula, …) look for.
    static func writeJPEG(_ image: CGImage, to url: URL, quality: Double = 0.9) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw PanoramaError.writeFailed
        }
        let meta = CGImageMetadataCreateMutable()
        let ns = "http://ns.google.com/photos/1.0/panorama/" as CFString
        guard CGImageMetadataRegisterNamespaceForPrefix(meta, ns, "GPano" as CFString, nil) else { throw PanoramaError.writeFailed }
        let values: [(String, String)] = [
            ("ProjectionType", "equirectangular"),
            ("UsePanoramaViewer", "True"),
            ("CroppedAreaImageWidthPixels", "\(image.width)"),
            ("CroppedAreaImageHeightPixels", "\(image.height)"),
            ("FullPanoWidthPixels", "\(image.width)"),
            ("FullPanoHeightPixels", "\(image.height)"),
            ("CroppedAreaLeftPixels", "0"),
            ("CroppedAreaTopPixels", "0"),
        ]
        for (key, value) in values {
            CGImageMetadataSetValueWithPath(meta, nil, "GPano:\(key)" as CFString, value as CFString)
        }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImageAndMetadata(dest, image, meta, options)
        guard CGImageDestinationFinalize(dest) else { throw PanoramaError.writeFailed }
    }
}
