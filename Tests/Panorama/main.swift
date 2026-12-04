// Checks PanoramaStitcher against a synthetic scene. Built and run by CI on a Mac:
//   swiftc -O App/Sources/Panorama/PanoramaStitcher.swift Tests/Panorama/main.swift -o pano-test && ./pano-test
//
// 30 photos are rendered from a known 360 scene, laid out like the app's guided capture (12 at the horizon,
// 8 looking up, 8 looking down, one straight up and one straight down), each with a slightly different
// brightness. Their directions are then knocked 0.5-1.2 degrees off, as ARKit's can be, and the stitcher must
// (1) find the true directions again and (2) reproduce the scene.
//
// A second scene (plan C1-C3) has a level horizon, a window 4x brighter than the normal exposure can hold and a
// plain floor with a dark blob straight down (the photographer's feet). It checks bright-window fusion, the floor
// patch, the horizon and the smaller shared copies.

import Foundation
import CoreGraphics
import ImageIO
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

// MARK: Scene: coloured cells (7.5 degrees) with fine stripes, so there is detail to line up on.

func cellHash(_ i: Int, _ j: Int, _ c: Int) -> Double {
    var h = UInt64(bitPattern: Int64(i &* 73856093 ^ j &* 19349663 ^ c &* 83492791))
    h ^= h >> 33; h = h &* 0xff51afd7ed558ccd; h ^= h >> 33
    return Double(h % 1000) / 999
}

func scene(_ d: SIMD3<Double>) -> SIMD3<Double> {
    let lon = atan2(d.x, -d.z), lat = asin(max(-1, min(1, d.y)))
    let i = Int(floor((lon + .pi) / (.pi / 24))), j = Int(floor((lat + .pi / 2) / (.pi / 24)))
    let stripes: Double = 25 * sin(lon * 37) * sin(lat * 41)
    let r: Double = 40 + 170 * cellHash(i, j, 0) + stripes
    let g: Double = 40 + 170 * cellHash(i, j, 1) + stripes
    let b: Double = 40 + 170 * cellHash(i, j, 2) - stripes
    return SIMD3<Double>(r, g, b)
}

func rotY(_ a: Double) -> simd_double3x3 { simd_double3x3(rows: [SIMD3<Double>(cos(a), 0, sin(a)), SIMD3<Double>(0, 1, 0), SIMD3<Double>(-sin(a), 0, cos(a))]) }
func rotX(_ a: Double) -> simd_double3x3 { simd_double3x3(rows: [SIMD3<Double>(1, 0, 0), SIMD3<Double>(0, cos(a), -sin(a)), SIMD3<Double>(0, sin(a), cos(a))]) }
func rotZ(_ a: Double) -> simd_double3x3 { simd_double3x3(rows: [SIMD3<Double>(cos(a), -sin(a), 0), SIMD3<Double>(sin(a), cos(a), 0), SIMD3<Double>(0, 0, 1)]) }
func angle(_ a: simd_double3x3, _ b: simd_double3x3) -> Double {
    let d = a * b.transpose
    return acos(max(-1, min(1, (d[0][0] + d[1][1] + d[2][2] - 1) / 2))) * 180 / .pi
}

var seed: UInt64 = 12345
func random() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(1 << 53) }

// MARK: Photos

let W = 640, H = 480, F = 480.0                           // about 67 x 53 degrees, held in portrait
let cx = Double(W - 1) / 2, cy = Double(H - 1) / 2
var layout: [(yaw: Double, pitch: Double)] = []
for k in 0..<12 { layout.append((Double(k) * 30, 0)) }
for k in 0..<8 { layout.append((Double(k) * 45 + 22.5, 45)) }
for k in 0..<8 { layout.append((Double(k) * 45 + 22.5, -45)) }
layout.append((0, 89.9)); layout.append((0, -89.9))

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pano-test-\(getpid())")
try? FileManager.default.removeItem(at: folder)
try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func writePNG(_ pixels: [UInt8], _ w: Int, _ h: Int, _ url: URL) {
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    _ = CGImageDestinationFinalize(dest)
}

print("Rendering \(layout.count) photos…")
var truth: [simd_double3x3] = []
var shots: [PanoShot] = []
for (n, l) in layout.enumerated() {
    let R = rotY(-l.yaw * .pi / 180) * rotX(l.pitch * .pi / 180) * rotZ(-.pi / 2)
    truth.append(R)
    let gain = 0.92 + 0.16 * random()
    var px = [UInt8](repeating: 255, count: W * H * 4)
    for v in 0..<H {
        for u in 0..<W {
            var c = SIMD3<Double>(repeating: 0)
            for (du, dv) in [(-0.25, -0.25), (0.25, -0.25), (-0.25, 0.25), (0.25, 0.25)] {
                let k = SIMD3<Double>((Double(u) + du - cx) / F, -(Double(v) + dv - cy) / F, -1)
                c += scene(simd_normalize(R * k))
            }
            c = c / 4 * gain
            let p = (v * W + u) * 4
            px[p] = UInt8(max(0, min(255, c.x))); px[p + 1] = UInt8(max(0, min(255, c.y))); px[p + 2] = UInt8(max(0, min(255, c.z)))
        }
    }
    let name = String(format: "shot_%02d.png", n)
    writePNG(px, W, H, folder.appendingPathComponent(name))
    var s = PanoShot(file: name, width: W, height: H, fx: F, fy: F, cx: cx, cy: cy, rotation: [Double](repeating: 0, count: 9))
    s.matrix = R
    shots.append(s)
}

// Knock every direction but the first off by 0.5-1.2 degrees.
var off = shots
var initialError: [Double] = []
for k in 1..<off.count {
    var axis = SIMD3<Double>(random() - 0.5, random() - 0.5, random() - 0.5)
    axis = simd_normalize(axis)
    let w = axis * ((0.5 + 0.7 * random()) * .pi / 180)
    off[k].matrix = PanoramaStitcher.exp(w) * truth[k]
    initialError.append(angle(off[k].matrix, truth[k]))
}

// MARK: Stitch three ways and compare with the scene

let outW = 2048, outH = 1024
let forward = truth[0] * SIMD3<Double>(0, 0, -1)
let yaw0 = atan2(forward.x, -forward.z)

func pixels(_ img: CGImage) -> [UInt8] {
    var buf = [UInt8](repeating: 0, count: img.width * img.height * 4)
    buf.withUnsafeMutableBytes { raw in
        let ctx = CGContext(data: raw.baseAddress, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    }
    return buf
}

/// Mean difference from the scene (0-255), away from the poles; and the share of pixels more than 40 out
/// (doubled edges show up there).
func compare(_ img: CGImage) -> (mean: Double, bad: Double) {
    let px = pixels(img)
    var total = 0.0, n = 0.0, bad = 0.0
    for y in stride(from: 0, to: outH, by: 2) {
        let lat = Double.pi / 2 - (Double(y) + 0.5) / Double(outH) * .pi
        guard abs(lat) < 75 * .pi / 180 else { continue }
        for x in stride(from: 0, to: outW, by: 2) {
            let lon = (Double(x) + 0.5) / Double(outW) * 2 * .pi - .pi + yaw0
            let s = scene(SIMD3<Double>(cos(lat) * sin(lon), sin(lat), -cos(lat) * cos(lon)))
            let p = (y * outW + x) * 4
            let e0: Double = abs(Double(px[p]) - s.x)
            let e1: Double = abs(Double(px[p + 1]) - s.y)
            let e2: Double = abs(Double(px[p + 2]) - s.z)
            let e: Double = (e0 + e1 + e2) / 3
            total += e; n += 1
            if e > 40 { bad += 1 }
        }
    }
    return (total / n, bad / n)
}

var options = PanoramaStitcher.Options()
options.width = outW

print("Stitching with the true directions…")
options.refine = false
let exact = try PanoramaStitcher.stitch(folder: folder, shots: shots, options: options)
let eExact = compare(exact.image)

print("Stitching with directions 0.5-1.2° off, no fine-tuning…")
let rough = try PanoramaStitcher.stitch(folder: folder, shots: off, options: options)
let eRough = compare(rough.image)

print("Stitching with directions 0.5-1.2° off, fine-tuned…")
options.refine = true
let tuned = try PanoramaStitcher.stitch(folder: folder, shots: off, options: options)
let eTuned = compare(tuned.image)
let tunedError = (1..<truth.count).map { angle(tuned.rotations[$0], truth[$0]) }

print("")
print(tuned.report.summary)
print("")
print(String(format: "direction error: %.2f° before, %.2f° after (worst %.2f°)",
             PanoramaStitcher.median(initialError), PanoramaStitcher.median(tunedError), tunedError.max() ?? 0))
print(String(format: "difference from the scene:  true directions %.1f (%.2f%% bad)   off %.1f (%.2f%% bad)   fine-tuned %.1f (%.2f%% bad)",
             eExact.mean, eExact.bad * 100, eRough.mean, eRough.bad * 100, eTuned.mean, eTuned.bad * 100))
print(String(format: "time for the fine-tuned stitch: %.1f s", tuned.report.seconds))
print("")

check(tuned.report.refinementKept, "fine-tuning was kept")
check(PanoramaStitcher.median(tunedError) < 0.35 * PanoramaStitcher.median(initialError), "fine-tuning removes most of the direction error")
check(eTuned.mean < eRough.mean * 0.8, "fine-tuned panorama is closer to the scene than the rough one")
check(eTuned.bad < eRough.bad * 0.5, "fine-tuning removes most doubled edges")
check(eTuned.mean < eExact.mean * 1.5 + 2, "fine-tuned panorama is nearly as good as with the true directions")
check(eExact.mean < 12, "with the true directions the panorama matches the scene")
check(tuned.report.uncoveredFraction < 0.02, "the whole sphere is covered")

// The saved file must carry the tags 360 viewers look for.
let jpeg = folder.appendingPathComponent("pano.jpg")
try PanoramaStitcher.writeJPEG(tuned.image, to: jpeg)
let source = CGImageSourceCreateWithURL(jpeg as CFURL, nil)!
let meta = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
let projection = meta.flatMap { CGImageMetadataCopyStringValueWithPath($0, nil, "GPano:ProjectionType" as CFString) as String? }
check(projection == "equirectangular", "saved JPEG is tagged as a 360 panorama")

/// FNV-1a of an image's pixels. Printed so a run can be compared with one of an older stitcher (no dark photos and
/// no floor patch must give exactly the same panorama as before plan C).
func fnv(_ px: [UInt8]) -> UInt64 {
    var h: UInt64 = 0xcbf29ce484222325
    for b in px { h ^= UInt64(b); h = h &* 0x100000001b3 }
    return h
}
print("HASH exact \(fnv(pixels(exact.image))) rough \(fnv(pixels(rough.image))) tuned \(fnv(pixels(tuned.image)))")

// MARK: Scene B (plan C1-C3)

print("")
print("Scene B: bright window, floor, horizon")
let windowLon = (30.0 * Double.pi / 180)...(75.0 * Double.pi / 180)
let windowLat = (8.0 * Double.pi / 180)...(40.0 * Double.pi / 180)
let floorColour = SIMD3<Double>(110, 100, 90)
let blobDegrees = 14.0

func lonLat(_ d: SIMD3<Double>) -> (Double, Double) { (atan2(d.x, -d.z), asin(max(-1, min(1, d.y)))) }

/// Inside the window, or within `margin` radians of it.
func nearWindow(_ lon: Double, _ lat: Double, margin: Double) -> Bool {
    var l = lon
    while l < windowLon.lowerBound - Double.pi { l += 2 * Double.pi }
    while l > windowLon.upperBound + Double.pi { l -= 2 * Double.pi }
    return l > windowLon.lowerBound - margin && l < windowLon.upperBound + margin
        && lat > windowLat.lowerBound - margin && lat < windowLat.upperBound + margin
}

/// Stored value (0-255) of everything but the window: bright above the horizon, dark below, a plain floor.
func sceneB(_ d: SIMD3<Double>) -> SIMD3<Double> {
    let (lon, lat) = lonLat(d)
    if lat < -50 * Double.pi / 180 {
        let t: Double = 6 * sin(lon * 40) * sin(lat * 40)
        return floorColour + SIMD3<Double>(t, t, t)
    }
    let base = scene(d) * 0.25
    let lift: Double = lat >= 0 ? 150 : 30
    return base + SIMD3<Double>(lift, lift, lift)
}

/// Light (normal photo's white = 1). The window is 1.2-3.6: clipped in the normal photo, held by one 4x darker.
func radianceB(_ d: SIMD3<Double>) -> SIMD3<Double> {
    let (lon, lat) = lonLat(d)
    if nearWindow(lon, lat, margin: 0) {
        let i = Int(floor(lon / (Double.pi / 90))), j = Int(floor(lat / (Double.pi / 90)))
        let stripes: Double = 0.5 + 0.5 * sin(lon * 70) * sin(lat * 70)
        let t: Double = 0.5 * cellHash(i, j, 5) + 0.5 * stripes
        let L: Double = 1.2 + 2.4 * t
        return SIMD3<Double>(L, L * 0.97, L * 0.92)
    }
    let v = sceneB(d) / 255
    return SIMD3<Double>(pow(max(0, v.x), 2.2), pow(max(0, v.y), 2.2), pow(max(0, v.z), 2.2))
}

func store(_ L: Double, _ gain: Double) -> UInt8 { UInt8(max(0, min(255, 255 * pow(max(0, L), 1 / 2.2) * gain)).rounded()) }

print("Rendering \(layout.count) photos, with a 2-stop darker copy where more than 8% is clipped…")
var shotsB: [PanoShot] = []
let blobCos = cos(blobDegrees * Double.pi / 180)
for (n, R) in truth.enumerated() {
    let gain = 0.92 + 0.16 * random()
    var normal = [UInt8](repeating: 255, count: W * H * 4)
    var dark = [UInt8](repeating: 255, count: W * H * 4)
    var luma = [UInt8](repeating: 0, count: W * H)
    for v in 0..<H {
        for u in 0..<W {
            var L = SIMD3<Double>(repeating: 0)
            for (du, dv) in [(-0.25, -0.25), (0.25, -0.25), (-0.25, 0.25), (0.25, 0.25)] {
                let k = SIMD3<Double>((Double(u) + du - cx) / F, -(Double(v) + dv - cy) / F, -1)
                let d = simd_normalize(R * k)
                // The photographer's feet: a dark blob straight down, in the photos only.
                if -d.y > blobCos { L += SIMD3<Double>(0.002, 0.002, 0.002); continue }
                L += radianceB(d)
            }
            L /= 4
            let p = (v * W + u) * 4
            for c in 0..<3 {
                normal[p + c] = store(L[c], gain)
                dark[p + c] = store(L[c] / 4, gain)
            }
            let y: Double = 0.299 * Double(normal[p]) + 0.587 * Double(normal[p + 1]) + 0.114 * Double(normal[p + 2])
            luma[v * W + u] = UInt8(min(255, y.rounded()))
        }
    }
    let name = String(format: "b_%02d.png", n)
    writePNG(normal, W, H, folder.appendingPathComponent(name))
    var s = PanoShot(file: name, width: W, height: H, fx: F, fy: F, cx: cx, cy: cy, rotation: [Double](repeating: 0, count: 9))
    s.matrix = R
    let clipped: Double = luma.withUnsafeBufferPointer {
        PanoramaStitcher.clippedFraction($0.baseAddress!, width: W, height: H, rowBytes: W, step: 4)
    }
    if clipped > PanoramaStitcher.brightClipShare {
        writePNG(dark, W, H, folder.appendingPathComponent(PanoShot.darkName(for: name)))
        s.dark = true
        s.darkRatio = 4
    }
    shotsB.append(s)
}
let darkCount = shotsB.filter { $0.dark == true }.count
print("photos with a darker copy: \(darkCount)")
check(darkCount >= 2 && darkCount < shotsB.count, "only the photos facing the window get a darker copy")
check(PanoShot.darkName(for: "shot_03.jpg") == "shot_03_dark.jpg", "dark photo file name")

// Old captures: shots.json without the new fields must still load, and new ones round-trip.
let oldJSON = "{\"version\":1,\"created\":0,\"shots\":[{\"file\":\"shot_00.jpg\",\"width\":4,\"height\":3,\"fx\":1,\"fy\":1,\"cx\":1,\"cy\":1,\"rotation\":[1,0,0,0,1,0,0,0,1]}]}"
let oldCapture = try? JSONDecoder().decode(PanoCapture.self, from: Data(oldJSON.utf8))
check(oldCapture?.shots.first?.dark == nil, "shots.json from before plan C still loads")
let roundTrip = try? JSONDecoder().decode(PanoCapture.self, from: JSONEncoder().encode(PanoCapture(shots: shotsB)))
check(roundTrip?.shots.filter { $0.dark == true }.count == darkCount, "dark flags survive shots.json")

var optionsB = PanoramaStitcher.Options()
optionsB.width = outW
optionsB.refine = false
let noDarkShots: [PanoShot] = shotsB.map { var s = $0; s.dark = nil; s.darkRatio = nil; return s }

print("Stitching scene B: with darker copies, without, and with them switched off…")
let fused = try PanoramaStitcher.stitch(folder: folder, shots: shotsB, options: optionsB)
let plain = try PanoramaStitcher.stitch(folder: folder, shots: noDarkShots, options: optionsB)
var optionsOff = optionsB
optionsOff.fuseDark = false
let switchedOff = try PanoramaStitcher.stitch(folder: folder, shots: shotsB, options: optionsOff)
let pxFused = pixels(fused.image), pxPlain = pixels(plain.image)
print(fused.report.summary)

check(fused.report.darkPhotos == darkCount && fused.report.darkRejected == 0, "every darker copy was used")
check(pixels(switchedOff.image) == pxPlain, "with the setting off, dark photos change nothing (bit for bit)")

func latOf(_ y: Int) -> Double { Double.pi / 2 - (Double(y) + 0.5) / Double(outH) * Double.pi }
func lonOf(_ x: Int, yaw: Double) -> Double { (Double(x) + 0.5) / Double(outW) * 2 * Double.pi - Double.pi + yaw }
func dirOf(_ lon: Double, _ lat: Double) -> SIMD3<Double> { SIMD3<Double>(cos(lat) * sin(lon), sin(lat), -cos(lat) * cos(lon)) }
func lumaOf(_ px: [UInt8], _ p: Int) -> Double { 0.299 * Double(px[p]) + 0.587 * Double(px[p + 1]) + 0.114 * Double(px[p + 2]) }

/// Mean difference from scene B away from the poles and the window (with a margin for the blend).
func compareB(_ px: [UInt8]) -> Double {
    var total = 0.0, n = 0.0
    for y in stride(from: 0, to: outH, by: 2) {
        let lat = latOf(y)
        guard abs(lat) < 75 * Double.pi / 180 else { continue }
        for x in stride(from: 0, to: outW, by: 2) {
            let lon = lonOf(x, yaw: yaw0)
            guard !nearWindow(lon, lat, margin: 6 * Double.pi / 180) else { continue }
            let s = sceneB(dirOf(lon, lat))
            let p = (y * outW + x) * 4
            let e: Double = (abs(Double(px[p]) - s.x) + abs(Double(px[p + 1]) - s.y) + abs(Double(px[p + 2]) - s.z)) / 3
            total += e; n += 1
        }
    }
    return total / n
}

/// Inside the window (3° in from its edges): standard deviation of the panorama and its correlation with the light.
func windowDetail(_ px: [UInt8]) -> (std: Double, corr: Double) {
    var a: [Double] = [], b: [Double] = []
    for y in 0..<outH {
        let lat = latOf(y)
        for x in stride(from: 0, to: outW, by: 1) {
            let lon = lonOf(x, yaw: yaw0)
            guard nearWindow(lon, lat, margin: -3 * Double.pi / 180) else { continue }
            let L = radianceB(dirOf(lon, lat))
            a.append(lumaOf(px, (y * outW + x) * 4))
            b.append(0.299 * L.x + 0.587 * L.y + 0.114 * L.z)
        }
    }
    let n = Double(a.count)
    let ma = a.reduce(0, +) / n, mb = b.reduce(0, +) / n
    var sab = 0.0, saa = 0.0, sbb = 0.0
    for k in 0..<a.count { sab += (a[k] - ma) * (b[k] - mb); saa += (a[k] - ma) * (a[k] - ma); sbb += (b[k] - mb) * (b[k] - mb) }
    return ((saa / n).squareRoot(), saa > 0 && sbb > 0 ? sab / (saa * sbb).squareRoot() : 0)
}

let detailFused = windowDetail(pxFused), detailPlain = windowDetail(pxPlain)
let eFused = compareB(pxFused), ePlain = compareB(pxPlain)
print(String(format: "window: spread %.1f, follows the scene %.2f with darker copies; spread %.1f, %.2f without",
             detailFused.std, detailFused.corr, detailPlain.std, detailPlain.corr))
print(String(format: "difference from the scene outside the window: %.1f with darker copies, %.1f without", eFused, ePlain))
check(detailFused.corr > 0.7, "the window keeps its detail with darker copies")
check(detailFused.std > 3 && detailFused.corr > detailPlain.corr + 0.3, "and it is lost without them (clipped)")
check(eFused < 12 && ePlain < 12, "outside the window the panorama still matches the scene")
let gainsOK = fused.report.gains.allSatisfy { g in [g.x, g.y, g.z].allSatisfy { $0 > 0.85 && $0 < 1.18 } }
check(!fused.report.gains.isEmpty && gainsOK, "brightness matching still works with fused photos")

// MARK: Horizon (plan C3): ARKit's directions are gravity aligned, so the horizon must come out level.

func horizonRows(_ px: [UInt8]) -> [Int] {
    var rows: [Int] = []
    for x in 0..<outW {
        var best = 0, bestDrop = -1e9
        for y in (outH / 2 - 12)...(outH / 2 + 12) {
            let drop = lumaOf(px, ((y - 1) * outW + x) * 4) - lumaOf(px, (y * outW + x) * 4)
            if drop > bestDrop { bestDrop = drop; best = y }
        }
        rows.append(best)
    }
    return rows
}
for (name, px) in [("with darker copies", pxFused), ("without", pxPlain)] {
    let rows = horizonRows(px)
    let lo = rows.min() ?? 0, hi = rows.max() ?? 0
    print("horizon \(name): rows \(lo) to \(hi) (expected \(outH / 2))")
    check(lo >= outH / 2 - 1 && hi <= outH / 2 + 1, "the horizon is level (\(name))")
}

// MARK: Floor patch (plan C2)

print("Stitching scene B with the floor patch…")
var optionsFloor = optionsB
optionsFloor.floorPatch = .blur
let patched = try PanoramaStitcher.stitch(folder: folder, shots: shotsB, options: optionsFloor)
let pxPatched = pixels(patched.image)

let capR = (90 + PanoramaStitcher.floorPatchPitch) * Double.pi / 180
let bandR = PanoramaStitcher.floorBandDegrees * Double.pi / 180
/// Rows wholly above the band (half a row of margin).
func aboveBand(_ y: Int) -> Bool { latOf(y) + Double.pi / 2 >= capR + bandR + 0.5 * Double.pi / Double(outH) }
func rowsEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    for y in 0..<outH where aboveBand(y) {
        let start = y * outW * 4
        if a[start..<(start + outW * 4)] != b[start..<(start + outW * 4)] { return false }
    }
    return true
}
/// Mean colour of the panorama between two distances from straight down (radians).
func meanColour(_ px: [UInt8], from r0: Double, to r1: Double) -> SIMD3<Double> {
    var sum = SIMD3<Double>(repeating: 0), n = 0.0
    for y in 0..<outH {
        let r = latOf(y) + Double.pi / 2
        guard r >= r0 && r < r1 else { continue }
        for x in 0..<outW {
            let p = (y * outW + x) * 4
            sum += SIMD3<Double>(Double(px[p]), Double(px[p + 1]), Double(px[p + 2])); n += 1
        }
    }
    return sum / max(1, n)
}
let deg = Double.pi / 180
let ring = meanColour(pxFused, from: 20 * deg, to: 28 * deg)
let blobBefore = meanColour(pxFused, from: 0, to: 12 * deg)
let blobAfter = meanColour(pxPatched, from: 0, to: 12 * deg)
func far(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { max(abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z)) }
print(String(format: "floor: ring %.0f %.0f %.0f; straight down %.0f %.0f %.0f before the patch, %.0f %.0f %.0f after",
             ring.x, ring.y, ring.z, blobBefore.x, blobBefore.y, blobBefore.z, blobAfter.x, blobAfter.y, blobAfter.z))
check(far(blobBefore, ring) > 40, "without the patch the feet show straight down")
check(far(blobAfter, ring) < 8 && far(blobAfter, floorColour) < 15, "the patch covers them with the floor colour")
check(rowsEqual(pxPatched, pxFused), "above the band the floor patch changes nothing")
check(patched.report.floorPatch == .blur, "the report names the floor patch")

// The disc, with a label (a white square) in the middle.
var copyDisc = pxFused
let labelSide = 32
let labelPixels = [UInt8](repeating: 255, count: labelSide * labelSide * 4)
let labelImage = CGImage(width: labelSide, height: labelSide, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: labelSide * 4,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                         provider: CGDataProvider(data: Data(labelPixels) as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
copyDisc.withUnsafeMutableBufferPointer { buf in
    PanoramaStitcher.applyFloorPatch(buf.baseAddress!, width: outW, height: outH, mode: .disc, label: labelImage)
}
let discRing = meanColour(copyDisc, from: 18 * deg, to: 19.5 * deg)
let discCentre = meanColour(copyDisc, from: 0, to: 2 * deg)
let disc = PanoramaStitcher.floorDiscColour
check(far(discRing, SIMD3<Double>(Double(disc.x), Double(disc.y), Double(disc.z))) < 3, "the disc is drawn below the patch line")
check(discCentre.x > 200 && discCentre.y > 200, "the label is drawn in the middle of the disc")
check(rowsEqual(copyDisc, pxFused), "above the band the disc changes nothing")

// MARK: Smaller copies keep the 360 tags (plan C3)

let small = folder.appendingPathComponent("pano-1024.jpg")
try PanoramaStitcher.writeResizedCopy(of: jpeg, width: 1024, to: small)
let smallSource = CGImageSourceCreateWithURL(small as CFURL, nil)!
let smallProps = CGImageSourceCopyPropertiesAtIndex(smallSource, 0, nil) as? [CFString: Any]
let smallW = smallProps?[kCGImagePropertyPixelWidth] as? Int, smallH = smallProps?[kCGImagePropertyPixelHeight] as? Int
let smallMeta = CGImageSourceCopyMetadataAtIndex(smallSource, 0, nil)
let smallProjection = smallMeta.flatMap { CGImageMetadataCopyStringValueWithPath($0, nil, "GPano:ProjectionType" as CFString) as String? }
let smallFull = smallMeta.flatMap { CGImageMetadataCopyStringValueWithPath($0, nil, "GPano:FullPanoWidthPixels" as CFString) as String? }
check(smallW == 1024 && smallH == 512, "smaller copy is 1024 × 512")
check(smallProjection == "equirectangular" && smallFull == "1024", "smaller copy keeps the 360 tags, with its own size")

try? FileManager.default.removeItem(at: folder)
if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All panorama checks passed")
