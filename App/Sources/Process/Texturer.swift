import Foundation
import UIKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import simd

/// Builds photo textures for a scanned mesh: every triangle takes its pixels from the photo
/// that saw it best (sharp, close, head-on, not blocked), and the used parts of the photos are
/// packed into a few large texture pages.
enum Texturer {
    static let pageSize = 4096
    static let maxPages = 10

    struct Progress { var message: String; var fraction: Double }

    /// Numbers from the last texturing run, for the processing report.
    static var lastStats = ""
    /// Crop each photo around the connected patches it covers (true) or around everything it covers (false).
    static var compactCharts: Bool { UserDefaults.standard.object(forKey: "compactTextures") as? Bool ?? true }

    /// `keyframes` is emptied once their small images and depth are no longer needed, so that memory is free
    /// before the large texture pages are drawn.
    /// `fullResolution` and `compact` default to today's Settings; a resumed run (plan E2) passes the ones the scan
    /// was finished with, since the photos on disk were taken at that size.
    static func build(mesh: MeshData, keyframes: inout [Keyframe], photos: URL, output folder: URL,
                      fullResolution: Bool? = nil, compact compactSetting: Bool? = nil,
                      progress: (Progress) -> Void) throws -> TexturedMesh {
        var frames = keyframes.filter { FileManager.default.fileExists(atPath: photos.appendingPathComponent(Keyframe.photoName($0.photo)).path) }
        let triCount = mesh.triangleCount
        guard !frames.isEmpty, triCount > 0 else { return TexturedMesh() }
        let full = fullResolution ?? Keyframe.fullResolution
        let W = Float(Keyframe.widthOfPhoto(full: full)), H = Float(Keyframe.heightOfPhoto(full: full))
        let k = W / Float(Keyframe.width)               // keyframe → photo pixel scale
        let dw = Keyframe.width, dh = Keyframe.height
        let flip: Float = SceneExport.facesTowardNormals(mesh) ? 1 : -1
        let meanSharpness = frames.reduce(0) { $0 + $1.sharpness } / Float(frames.count)
        let sharpWeight = frames.map { min(1.5, max(0.4, ($0.sharpness / max(meanSharpness, 1)).squareRoot())) }

        /// True when the point at camera depth `z`, seen at keyframe pixel (u, v), is really what the photo shows:
        /// nothing nearer is in front of it and the surface is actually there. "In front" is checked over a
        /// 5×5 patch of the photo's depth: camera positions are never perfect, and without that margin the edge
        /// of a chair or a person is painted onto the wall behind it.
        func visible(_ f: Keyframe, _ u: Float, _ v: Float, _ z: Float) -> Bool {
            guard !f.depth.isEmpty else { return true }
            let ui = Int(u), vi = Int(v)
            guard ui >= 2, vi >= 2, ui < dw - 2, vi < dh - 2 else { return true }
            let tol = 0.03 + 0.02 * z
            var nearest: Float = .greatestFiniteMagnitude
            for dy in -2...2 {
                for dx in -2...2 {
                    let d = Float(f.depth[(vi + dy) * dw + ui + dx])
                    if d > 0 { nearest = min(nearest, d) }
                }
            }
            if nearest < .greatestFiniteMagnitude && z - nearest > tol { return false }   // something in front
            let d = Float(f.depth[vi * dw + ui])
            if d > 0 && d - z > 0.08 + 0.04 * z { return false }                          // surface not where the mesh says
            return true
        }

        /// Score of seeing triangle t in photo fi (0 = not usable).
        func score(_ t: Int, _ fi: Int, relaxed: Bool = false) -> Float {
            let f = frames[fi]
            let a = mesh.positions[Int(mesh.indices[3 * t])], b = mesh.positions[Int(mesh.indices[3 * t + 1])], c = mesh.positions[Int(mesh.indices[3 * t + 2])]
            let centre = (a + b + c) / 3
            let n = mesh.faceNormal(t) * flip
            let toCam = f.cameraPosition - centre
            let dist = simd_length(toCam)
            let facing = simd_dot(n, toCam / max(dist, 0.001))
            // Grazing views smear pixels across the surface; only fairly head-on photos are used.
            guard facing > (relaxed ? 0.12 : 0.4) else { return 0 }
            for (i, p) in [a, b, c, centre].enumerated() {
                let q = f.worldToCamera * SIMD4(p, 1)
                let z = -q.z
                guard z > 0.15 else { return 0 }
                let u = f.fx * q.x / z + f.cx, v = f.cy - f.fy * q.y / z
                guard u * k > 3, v * k > 3, u * k < W - 3, v * k < H - 3 else { return 0 }
                if (!relaxed || i == 3) && !visible(f, u, v, z) { return 0 }
            }
            let qc = f.worldToCamera * SIMD4(centre, 1)
            let zc = -qc.z
            let u = (f.fx * qc.x / zc + f.cx) / Float(dw) - 0.5, v = (f.cy - f.fy * qc.y / zc) / Float(dh) - 0.5
            let centred = 1 - 0.6 * (u * u + v * v)
            // Head-on, close and sharp wins.
            return facing * facing * facing * centred * sharpWeight[fi] / ((0.3 + zc) * (0.3 + zc))
        }

        // Exposure: a brightness/colour gain per photo so neighbouring photos match.
        progress(Progress(message: String(localized: "Matching photo brightness…"), fraction: 0))
        let gains = exposureGains(mesh: mesh, frames: frames)

        /// The colour photo fi shows at a world point (from its small copy, with its gain), or nil if unusable.
        func colour(_ p: SIMD3<Float>, _ fi: Int) -> SIMD3<Float>? {
            let f = frames[fi]
            guard !f.rgb.isEmpty else { return nil }
            let q = f.worldToCamera * SIMD4(p, 1)
            let z = -q.z
            guard z > 0.15 else { return nil }
            let u = Int(f.fx * q.x / z + f.cx), v = Int(f.cy - f.fy * q.y / z)
            guard u >= 0, v >= 0, u < dw, v < dh else { return nil }
            let o = (v * dw + u) * 3
            let c = SIMD3<Float>(Float(f.rgb[o]), Float(f.rgb[o + 1]), Float(f.rgb[o + 2]))
            // Clipped and near-black pixels say nothing about brightness.
            guard c.max() < 250, c.min() > 8 else { return nil }
            return c * gains[fi]
        }

        // Pass 1: best view per triangle, counted as votes per photo. Along the way, the colour all the photos
        // that see a triangle agree on is noted, to level out patches later.
        progress(Progress(message: String(localized: "Choosing the best photo for each surface…"), fraction: 0.03))
        var best = [Int32](repeating: -1, count: triCount)
        var bestScore = [Float](repeating: 0, count: triCount)
        var agreed = [SIMD3<Float>](repeating: .zero, count: triCount)
        let chunks = max(1, min(64, triCount / 2000))
        let chunkSize = (triCount + chunks - 1) / chunks
        best.withUnsafeMutableBufferPointer { bestBuf in
            bestScore.withUnsafeMutableBufferPointer { scoreBuf in
              agreed.withUnsafeMutableBufferPointer { agreedBuf in
                DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                    for t in (ci * chunkSize)..<min(triCount, (ci + 1) * chunkSize) {
                        var bs: Float = 0, bi: Int32 = -1
                        var sum = SIMD3<Float>.zero, weight: Float = 0
                        let centre = (mesh.positions[Int(mesh.indices[3 * t])] + mesh.positions[Int(mesh.indices[3 * t + 1])] + mesh.positions[Int(mesh.indices[3 * t + 2])]) / 3
                        for fi in frames.indices {
                            let s = score(t, fi)
                            if s > bs { bs = s; bi = Int32(fi) }
                            if s > 0, let c = colour(centre, fi) { sum += c * s; weight += s }
                        }
                        bestBuf[t] = bi; scoreBuf[t] = bs
                        if weight > 0 { agreedBuf[t] = sum / weight }
                    }
                }
              }
            }
        }
        progress(Progress(message: String(localized: "Choosing the best photo for each surface…"), fraction: 0.4))

        // Pass 2: among near-best views prefer popular photos, which gives larger, seamless patches.
        var votes = [Int](repeating: 0, count: frames.count)
        for b in best where b >= 0 { votes[Int(b)] += 1 }
        let maxVotes = Float(max(1, votes.max() ?? 1))
        var choice = best
        choice.withUnsafeMutableBufferPointer { choiceBuf in
            DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                for t in (ci * chunkSize)..<min(triCount, (ci + 1) * chunkSize) where best[t] >= 0 {
                    var bs: Float = 0, bi = best[t]
                    for fi in frames.indices where votes[fi] > 0 {
                        let s = score(t, fi)
                        guard s > bestScore[t] * 0.6 else { continue }
                        let w = s * (0.6 + 0.4 * Float(votes[fi]) / maxVotes)
                        if w > bs { bs = w; bi = Int32(fi) }
                    }
                    choiceBuf[t] = bi
                }
            }
        }
        progress(Progress(message: String(localized: "Blending photo seams…"), fraction: 0.6))

        // Pass 3: let each triangle follow its neighbours' photo when that photo also sees it well,
        // which removes small islands and most visible seams.
        // Neighbours across shared edges, from a sorted edge list: a dictionary of arrays here used several
        // hundred megabytes on long scans. Three slots per triangle, −1 where there is no neighbour.
        var adjacency = [Int32](repeating: -1, count: triCount * 3)
        do {
            var edges = [(UInt64, Int32)]()
            edges.reserveCapacity(triCount * 3)
            for t in 0..<triCount {
                for j in 0..<3 {
                    let a = mesh.indices[3 * t + j], b = mesh.indices[3 * t + (j + 1) % 3]
                    edges.append((UInt64(min(a, b)) << 32 | UInt64(max(a, b)), Int32(t)))
                }
            }
            edges.sort { $0.0 < $1.0 }
            var fill = [UInt8](repeating: 0, count: triCount)
            var i = 0
            while i < edges.count {
                var j = i + 1
                while j < edges.count && edges[j].0 == edges[i].0 { j += 1 }
                if j - i == 2 {
                    let x = Int(edges[i].1), y = Int(edges[i + 1].1)
                    if fill[x] < 3 && fill[y] < 3 {
                        adjacency[3 * x + Int(fill[x])] = Int32(y); fill[x] += 1
                        adjacency[3 * y + Int(fill[y])] = Int32(x); fill[y] += 1
                    }
                }
                i = j
            }
        }
        func neighbours(_ t: Int) -> ArraySlice<Int32> { adjacency[(3 * t)..<(3 * t + 3)] }
        for _ in 0..<8 {
            for t in 0..<triCount where choice[t] >= 0 && adjacency[3 * t] >= 0 {
                var counts: [Int32: Int] = [:]
                for nb in neighbours(t) where nb >= 0 && choice[Int(nb)] >= 0 { counts[choice[Int(nb)], default: 0] += 1 }
                guard let top = counts.max(by: { $0.value < $1.value }), top.key != choice[t], top.value >= 2 else { continue }
                if score(t, Int(top.key)) >= bestScore[t] * 0.35 { choice[t] = top.key }
            }
        }

        // Surfaces no photo saw cleanly: take the best of the looser views rather than leaving them flat grey.
        choice.withUnsafeMutableBufferPointer { choiceBuf in
            DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                for t in (ci * chunkSize)..<min(triCount, (ci + 1) * chunkSize) where choiceBuf[t] < 0 {
                    var bs: Float = 0, bi: Int32 = -1
                    for fi in frames.indices {
                        let s = score(t, fi, relaxed: true)
                        if s > bs { bs = s; bi = Int32(fi) }
                    }
                    choiceBuf[t] = bi
                }
            }
        }

        // What each triangle's own photo shows there, next to the colour all photos agreed on: the difference
        // is levelled out per patch below, so patches from different photos meet without a step in brightness.
        progress(Progress(message: String(localized: "Matching photo brightness…"), fraction: 0.66))
        var own = [SIMD3<Float>](repeating: .zero, count: triCount)
        for t in 0..<triCount where choice[t] >= 0 && agreed[t] != .zero {
            let centre = (mesh.positions[Int(mesh.indices[3 * t])] + mesh.positions[Int(mesh.indices[3 * t + 1])] + mesh.positions[Int(mesh.indices[3 * t + 2])]) / 3
            if let c = colour(centre, Int(choice[t])) { own[t] = c }
        }
        // From here on only the camera poses are needed.
        keyframes = []
        frames = frames.map { var f = $0; f.rgb = []; f.depth = []; return f }

        progress(Progress(message: String(localized: "Packing photo textures…"), fraction: 0.7))

        // Group triangles by photo and find the part of each photo they use.
        let untextured = (0..<triCount).filter { choice[$0] < 0 }

        func pixel(_ p: SIMD3<Float>, _ f: Keyframe) -> SIMD2<Float> {
            let q = f.worldToCamera * SIMD4(p, 1)
            let z = -q.z
            return SIMD2((f.fx * q.x / z + f.cx) * k, (f.cy - f.fy * q.y / z) * k)
        }

        // Split each photo's triangles into connected patches ("charts") and crop only around each patch.
        // Cropping whole photos wastes most of the texture space on long scans and forces everything to shrink.
        var parent = [Int32](repeating: -1, count: triCount)
        for t in 0..<triCount where choice[t] >= 0 { parent[t] = Int32(t) }
        func root(_ x: Int32) -> Int32 {
            var r = x
            while parent[Int(r)] != r { r = parent[Int(r)] }
            var c = x
            while parent[Int(c)] != r { let next = parent[Int(c)]; parent[Int(c)] = r; c = next }
            return r
        }
        let compact = compactSetting ?? compactCharts
        for t in 0..<triCount where compact && choice[t] >= 0 {
            for nb in neighbours(t) where nb >= 0 && choice[Int(nb)] == choice[t] {
                let a = root(Int32(t)), b = root(nb)
                if a != b { parent[Int(max(a, b))] = min(a, b) }
            }
        }
        var chartOf: [Int32: Int] = [:]
        var chartTris: [[Int]] = []
        for t in 0..<triCount where choice[t] >= 0 {
            // Without compact charts, one crop per photo (the older behaviour).
            let r = compact ? root(Int32(t)) : choice[t]
            if let c = chartOf[r] { chartTris[c].append(t) } else { chartOf[r] = chartTris.count; chartTris.append([t]) }
        }
        chartOf = [:]
        adjacency = []

        struct Crop { var frame: Int; var tris: [Int]; var rect: CGRect; var page = 0; var origin = CGPoint.zero; var gain = SIMD3<Float>(1, 1, 1) }
        var crops: [Crop] = []
        crops.reserveCapacity(chartTris.count)
        for tris in chartTris {
            let fi = Int(choice[tris[0]])
            var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
            for t in tris {
                for j in 0..<3 {
                    let px = pixel(mesh.positions[Int(mesh.indices[3 * t + j])], frames[fi])
                    lo = simd_min(lo, px); hi = simd_max(hi, px)
                }
            }
            let pad: Float = 4
            lo = simd_max(lo - pad, .zero); hi = simd_min(hi + pad, SIMD2(W, H))
            hi = simd_max(hi, lo + 1)
            // The patch's gain: its photo's gain, times what brings the patch to the colour the photos agreed on.
            var gain = gains[fi]
            var wanted = SIMD3<Float>.zero, got = SIMD3<Float>.zero
            var samples = 0
            for t in tris where own[t] != .zero {
                wanted += agreed[t]; got += own[t]; samples += 1
            }
            if samples >= 12, got.min() > 1 {
                let level = simd_clamp(wanted / got, SIMD3<Float>(repeating: 0.8), SIMD3<Float>(repeating: 1.25))
                gain *= level
            }
            crops.append(Crop(frame: fi, tris: tris,
                              rect: CGRect(x: CGFloat(lo.x.rounded(.down)), y: CGFloat(lo.y.rounded(.down)),
                                           width: CGFloat((hi.x - lo.x).rounded(.up)), height: CGFloat((hi.y - lo.y).rounded(.up))),
                              gain: gain))
        }
        chartTris = []
        agreed = []
        own = []

        // Shrink everything evenly if the photos would need more than `maxPages` pages.
        let page = CGFloat(pageSize)
        let area = crops.reduce(CGFloat(0)) { $0 + ($1.rect.width + 2) * ($1.rect.height + 2) }
        var scale = min(1, sqrt(page * page * CGFloat(maxPages) * 0.8 / max(area, 1)))
        var pages = 1
        func pack() -> Bool {
            pages = 1
            var x: CGFloat = 0, y: CGFloat = 0, shelf: CGFloat = 0
            for i in crops.indices.sorted(by: { crops[$0].rect.height > crops[$1].rect.height }) {
                let w = (crops[i].rect.width * scale).rounded(.up) + 2, h = (crops[i].rect.height * scale).rounded(.up) + 2
                if x + w > page { x = 0; y += shelf; shelf = 0 }
                if y + h > page { pages += 1; x = 0; y = 0; shelf = 0 }
                if pages > maxPages { return false }
                crops[i].page = pages - 1
                crops[i].origin = CGPoint(x: x + 1, y: y + 1)
                x += w; shelf = max(shelf, h)
            }
            return true
        }
        while !pack() { scale *= 0.9 }
        lastStats = "photos \(frames.count), crops \(crops.count), pages \(pages), scale \(String(format: "%.2f", Double(scale))), untextured \(untextured.count) of \(triCount)"

        // Draw the pages into one reused bitmap and write each straight to disk. (Making a fresh image per page,
        // plus Core Image copies for the brightness fix, kept every page in memory and closed the app on long scans.)
        let side = pageSize
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw CocoaError(.fileWriteUnknown) }
        ctx.interpolationQuality = .high
        let rowBytes = ctx.bytesPerRow
        for p in 0..<pages {
            progress(Progress(message: String(localized: "Encoding texture \(p + 1) of \(pages)…"), fraction: 0.75 + 0.2 * Double(p) / Double(pages)))
            try autoreleasepool {
                ctx.setFillColor(gray: 0.5, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
                let byFrame = Dictionary(grouping: crops.filter { $0.page == p }, by: { $0.frame })
                for (fi, list) in byFrame {
                    autoreleasepool {
                        let url = photos.appendingPathComponent(Keyframe.photoName(frames[fi].photo))
                        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                              let photo = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
                        else { return }
                        for crop in list {
                            let g = crop.gain
                            let adjust = abs(g.x - 1) + abs(g.y - 1) + abs(g.z - 1) > 0.02
                            let gr = Int(g.x * 256), gg = Int(g.y * 256), gb = Int(g.z * 256)
                            guard let part = photo.cropping(to: crop.rect) else { continue }
                            let w = crop.rect.width * scale, h = crop.rect.height * scale
                            // Bitmap rows run top-down in memory, drawing coordinates bottom-up.
                            ctx.draw(part, in: CGRect(x: crop.origin.x, y: CGFloat(side) - crop.origin.y - h, width: w, height: h))
                            guard adjust else { continue }
                            let x0 = max(0, Int(crop.origin.x.rounded(.down))), x1 = min(side, Int((crop.origin.x + w).rounded(.up)))
                            let y0 = max(0, Int(crop.origin.y.rounded(.down))), y1 = min(side, Int((crop.origin.y + h).rounded(.up)))
                            guard x1 > x0, y1 > y0 else { continue }
                            for y in y0..<y1 {
                                let row = pixels + y * rowBytes
                                for x in x0..<x1 {
                                    let o = x * 4
                                    row[o] = UInt8(min(255, (Int(row[o]) * gr) >> 8))
                                    row[o + 1] = UInt8(min(255, (Int(row[o + 1]) * gg) >> 8))
                                    row[o + 2] = UInt8(min(255, (Int(row[o + 2]) * gb) >> 8))
                                }
                            }
                        }
                    }
                }
                let url = folder.appendingPathComponent(TexturedMesh.textureName(p))
                try? FileManager.default.removeItem(at: url)
                guard let image = ctx.makeImage(),
                      let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
                else { throw CocoaError(.fileWriteUnknown) }
                CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
                guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
            }
        }

        // Build the textured geometry (vertices are per triangle so each can have its own UVs).
        var result = TexturedMesh()
        result.pages = Array(repeating: TexturedMesh.Page(), count: pages)
        for crop in crops {
            let f = frames[crop.frame]
            // Move the page out so appends don't copy it.
            var pg = result.pages[crop.page]
            result.pages[crop.page] = TexturedMesh.Page()
            for t in crop.tris {
                for j in 0..<3 {
                    let vi = Int(mesh.indices[3 * t + j])
                    let px = pixel(mesh.positions[vi], f)
                    let u = (CGFloat(px.x) - crop.rect.minX) * scale + crop.origin.x
                    let v = (CGFloat(px.y) - crop.rect.minY) * scale + crop.origin.y
                    pg.indices.append(UInt32(pg.positions.count))
                    pg.positions.append(mesh.positions[vi])
                    if mesh.hasNormals { pg.normals.append(mesh.normals[vi]) }
                    pg.uvs.append(SIMD2(Float(u / page), Float(v / page)))
                }
            }
            result.pages[crop.page] = pg
        }
        var rest = MeshData()
        for t in untextured {
            for j in 0..<3 {
                let vi = Int(mesh.indices[3 * t + j])
                rest.indices.append(UInt32(rest.positions.count))
                rest.positions.append(mesh.positions[vi])
                if mesh.hasNormals { rest.normals.append(mesh.normals[vi]) }
                if mesh.hasColors { rest.colors.append(mesh.colors[vi]) }
            }
        }
        result.untextured = rest
        progress(Progress(message: String(localized: "Saving…"), fraction: 0.97))
        return result
    }

    /// Per-photo RGB gains that bring every photo's view of shared surfaces to the average of all views.
    static func exposureGains(mesh: MeshData, frames: [Keyframe]) -> [SIMD3<Float>] {
        let w = Keyframe.width, h = Keyframe.height
        var num = [SIMD3<Float>](repeating: .zero, count: frames.count)
        var den = [SIMD3<Float>](repeating: .zero, count: frames.count)
        let stride = max(1, mesh.vertexCount / 15000)
        var obs: [(Int, SIMD3<Float>)] = []
        for i in Swift.stride(from: 0, to: mesh.vertexCount, by: stride) {
            let p = mesh.positions[i]
            obs.removeAll(keepingCapacity: true)
            for (fi, f) in frames.enumerated() {
                let q = f.worldToCamera * SIMD4(p, 1)
                let z = -q.z
                guard z > 0.15 else { continue }
                let u = f.fx * q.x / z + f.cx, v = f.cy - f.fy * q.y / z
                guard u >= 1, v >= 1, u < Float(w - 1), v < Float(h - 1) else { continue }
                let ui = Int(u), vi = Int(v)
                if !f.depth.isEmpty {
                    let d = Float(f.depth[vi * w + ui])
                    if d > 0 && abs(d - z) > 0.05 + 0.03 * z { continue }
                }
                let o = (vi * w + ui) * 3
                let c = SIMD3<Float>(Float(f.rgb[o]), Float(f.rgb[o + 1]), Float(f.rgb[o + 2]))
                // Ignore clipped and near-black pixels; they carry no exposure information.
                if c.max() > 250 || c.min() < 8 { continue }
                obs.append((fi, c))
            }
            guard obs.count >= 2 else { continue }
            let mean = obs.reduce(SIMD3<Float>.zero) { $0 + $1.1 } / Float(obs.count)
            for (fi, c) in obs { num[fi] += mean; den[fi] += c }
        }
        return zip(num, den).map { pair -> SIMD3<Float> in
            let (n, d) = pair
            guard d.x > 0, d.y > 0, d.z > 0 else { return SIMD3(1, 1, 1) }
            let g = n / d
            return SIMD3(min(1.6, max(0.6, g.x)), min(1.6, max(0.6, g.y)), min(1.6, max(0.6, g.z)))
        }
    }
}
