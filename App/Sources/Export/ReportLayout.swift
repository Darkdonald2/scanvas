import Foundation
import CoreGraphics
import simd

/// A pinhole camera for the inspection report's renders (plan F2), in the model's stored coordinates (Y up).
/// The report sets SceneKit's camera from the same values (vertical field of view, look-at with `up`), and draws
/// the pin numbers where `project` puts them, so the numbers are crisp 2D text on top of the picture.
struct ReportCamera: Equatable {
    var eye: SIMD3<Float>
    var target: SIMD3<Float>
    var up: SIMD3<Float>
    /// Vertical field of view in degrees.
    var fovY: Float
    /// Picture width / height.
    var aspect: Float
    var near: Float
    var far: Float

    /// The camera's right, up and forward directions (unit length). `up` is replaced when it is parallel to the
    /// view direction, so the basis is always defined.
    var basis: (right: SIMD3<Float>, up: SIMD3<Float>, forward: SIMD3<Float>) {
        var f: SIMD3<Float> = target - eye
        if simd_length(f) < 1e-6 { f = SIMD3<Float>(0, 0, -1) }
        f = simd_normalize(f)
        var r: SIMD3<Float> = simd_cross(f, up)
        if simd_length(r) < 1e-4 {
            let other: SIMD3<Float> = abs(f.y) > 0.9 ? SIMD3<Float>(0, 0, -1) : SIMD3<Float>(0, 1, 0)
            r = simd_cross(f, other)
        }
        r = simd_normalize(r)
        let u: SIMD3<Float> = simd_cross(r, f)
        return (r, u, f)
    }

    /// The up direction SceneKit should use (`basis.up`), so the render matches `project`.
    var upVector: SIMD3<Float> { basis.up }

    /// Where `p` lands on the picture: 0…1 from the left and from the top. Nil when it is behind the camera or
    /// closer than `near`. Points outside the picture give values outside 0…1.
    func project(_ p: SIMD3<Float>) -> SIMD2<Float>? {
        let b = basis
        let d: SIMD3<Float> = p - eye
        let z: Float = simd_dot(d, b.forward)
        if z < max(near, 1e-5) { return nil }
        let x: Float = simd_dot(d, b.right) / z
        let y: Float = simd_dot(d, b.up) / z
        let t: Float = tan(fovY * Float.pi / 360)
        let a: Float = max(aspect, 1e-3)
        let nx: Float = x / (t * a)
        let ny: Float = y / t
        return SIMD2<Float>((nx + 1) / 2, (1 - ny) / 2)
    }
}

/// Layout decisions for the inspection report that need no UIKit: camera poses, pagination and fitting.
enum ReportLayout {
    /// How far the close-up camera stands from a pin, along its surface normal.
    static let closeUpDistance: Float = 1.5
    static let closeUpFov: Float = 50
    static let overviewFov: Float = 40

    /// The direction used when a pin has no normal: from above and to one side.
    static let fallbackDirection: SIMD3<Float> = simd_normalize(SIMD3<Float>(0.5, 0.7, 0.5))

    /// A camera looking at `pin` along its normal from `distance`. A zero normal uses `fallbackDirection`. When
    /// the view is nearly vertical (a pin on a floor or ceiling), the picture's top is the model's −Z, like the
    /// top view.
    static func closeUp(pin: SIMD3<Float>, normal: SIMD3<Float>, distance: Float = closeUpDistance,
                        aspect: Float, fovY: Float = closeUpFov) -> ReportCamera {
        var n: SIMD3<Float> = normal
        let len = simd_length(n)
        if !(len > 1e-4) || !len.isFinite { n = fallbackDirection } else { n = n / len }
        let d: Float = distance > 0.05 ? distance : closeUpDistance
        let eye: SIMD3<Float> = pin + n * d
        let up: SIMD3<Float> = abs(n.y) > 0.9 ? SIMD3<Float>(0, 0, -1) : SIMD3<Float>(0, 1, 0)
        return ReportCamera(eye: eye, target: pin, up: up, fovY: fovY, aspect: aspect, near: 0.03, far: d + 200)
    }

    /// Straight down on the model's bounds (`lo`, `hi`), far enough up that the whole top of the bounds fits,
    /// with −Z (the CAD drawings' +Y) at the top of the picture.
    static func topDown(lo: SIMD3<Float>, hi: SIMD3<Float>, aspect: Float, fovY: Float = overviewFov) -> ReportCamera {
        let c: SIMD3<Float> = (lo + hi) / 2
        let halfW: Float = max((hi.x - lo.x) / 2, 0.25)
        let halfD: Float = max((hi.z - lo.z) / 2, 0.25)
        let t: Float = tan(fovY * Float.pi / 360)
        let a: Float = max(aspect, 1e-3)
        let need: Float = max(halfD / t, halfW / (t * a)) * 1.08
        let height: Float = max(hi.y - lo.y, 0)
        let eye = SIMD3<Float>(c.x, hi.y + need, c.z)
        let target = SIMD3<Float>(c.x, lo.y, c.z)
        let near: Float = max(0.02, need * 0.5)
        let far: Float = need + height + 10
        return ReportCamera(eye: eye, target: target, up: SIMD3<Float>(0, 0, -1), fovY: fovY, aspect: aspect,
                            near: near, far: far)
    }

    /// The overview page's three-quarter direction (from the model's centre toward the camera).
    static let perspectiveDirection = SIMD3<Float>(0.9, 1.0, 1.1)
    /// The cover's direction: the opposite corner, so the cover and the overview show different sides.
    static let coverDirection = SIMD3<Float>(-1.1, 1.0, 0.9)

    /// A three-quarter view from above along `direction`, far enough that the bounds' sphere fits the picture.
    /// A zero direction uses `perspectiveDirection`.
    static func perspective(lo: SIMD3<Float>, hi: SIMD3<Float>, aspect: Float, fovY: Float = overviewFov,
                            direction: SIMD3<Float> = perspectiveDirection) -> ReportCamera {
        let c: SIMD3<Float> = (lo + hi) / 2
        let r: Float = max(simd_length(hi - lo) / 2, 0.3)
        let half: Float = fovY * Float.pi / 360
        let a: Float = max(aspect, 1e-3)
        let halfX: Float = atan(tan(half) * a)
        let limit: Float = min(half, halfX)
        let distance: Float = r / sin(limit) * 1.02
        let len: Float = simd_length(direction)
        let raw: SIMD3<Float> = (len > 1e-4 && len.isFinite) ? direction : perspectiveDirection
        let dir: SIMD3<Float> = simd_normalize(raw)
        let eye: SIMD3<Float> = c + dir * distance
        let near: Float = max(0.02, (distance - r) * 0.5)
        return ReportCamera(eye: eye, target: c, up: SIMD3<Float>(0, 1, 0), fovY: fovY, aspect: aspect,
                            near: near, far: distance + r * 2 + 10)
    }

    /// Lines of text in a laid-out height when every line is `lineHeight` tall (fixed line height).
    static func lineCount(height: Double, lineHeight: Double) -> Int {
        guard height > 0, lineHeight > 0, height.isFinite else { return 0 }
        let n = (height / lineHeight - 0.05).rounded(.up)
        return max(1, Int(n))
    }

    /// Splits `count` items of equal height (text lines or table rows) over pages. `firstRoom` is the height left
    /// on the current page, `pageRoom` the height on each new page (both after any header repeated on every
    /// page). Returns how many items go on each page in order; the first entry is 0 when not even one fits on the
    /// current page (start a new page first). Every later page takes at least one item, so it always ends.
    static func split(count: Int, itemHeight: Double, firstRoom: Double, pageRoom: Double) -> [Int] {
        guard count > 0 else { return [] }
        guard itemHeight > 0, itemHeight.isFinite else { return [count] }
        var out: [Int] = []
        var left = count
        let first = max(0, min(left, Int((max(firstRoom, 0) / itemHeight + 1e-9).rounded(.down))))
        out.append(first)
        left -= first
        let perPage = max(1, Int((max(pageRoom, 0) / itemHeight + 1e-9).rounded(.down)))
        while left > 0 {
            let n = min(left, perPage)
            out.append(n)
            left -= n
        }
        return out
    }

    /// `size` scaled to fit inside `box` keeping its shape, centred. A zero or invalid size gives a zero-size
    /// rectangle at the box's centre.
    static func aspectFit(_ size: CGSize, in box: CGRect) -> CGRect {
        let center = CGPoint(x: box.midX, y: box.midY)
        let ok = size.width > 0 && size.height > 0 && size.width.isFinite && size.height.isFinite
        guard ok, box.width > 0, box.height > 0 else { return CGRect(origin: center, size: .zero) }
        let k = min(box.width / size.width, box.height / size.height)
        let w = size.width * k
        let h = size.height * k
        return CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
    }

    /// A projected point (0…1) placed in a drawn picture's rectangle; nil when it falls outside the picture.
    static func place(_ uv: SIMD2<Float>, in rect: CGRect) -> CGPoint? {
        guard uv.x >= 0, uv.x <= 1, uv.y >= 0, uv.y <= 1 else { return nil }
        let x = rect.minX + CGFloat(uv.x) * rect.width
        let y = rect.minY + CGFloat(uv.y) * rect.height
        return CGPoint(x: x, y: y)
    }

    // MARK: Pages and pictures

    /// Pixel width of every render (about 1600, plan F2).
    static let renderWidth = 1600

    /// The pixel size of a render shown in a box of `box` points: `width` wide, the box's shape, the height kept
    /// between 200 and 2400. A zero or invalid box gives a 4:3 picture.
    static func renderSize(for box: CGSize, width: Int = renderWidth) -> (width: Int, height: Int) {
        let w = max(64, width)
        let ok = box.width > 1 && box.height > 1 && box.width.isFinite && box.height.isFinite
        guard ok else { return (w, w * 3 / 4) }
        let h = Double(w) * Double(box.height) / Double(box.width)
        let clamped = min(2400, max(200, h.rounded()))
        return (w, Int(clamped))
    }

    /// True when a piece `height` tall does not fit between `y` and `bottom` and a new page would help (the page
    /// is not already empty, i.e. `y` is below `pageTop`). A piece taller than a whole page then goes on the empty
    /// page anyway (and is clipped or shrunk by the caller), so layout always moves on.
    static func needsNewPage(height: Double, y: Double, bottom: Double, pageTop: Double) -> Bool {
        guard height.isFinite else { return false }
        if y + height <= bottom + 1e-6 { return false }
        return y > pageTop + 1e-6
    }

    /// Where a note's pictures go below `top`: the photo on the left and the close-up on the right, each half the
    /// width (less half the gap), or the close-up alone across the full width when there is no photo.
    static func noteImageBoxes(x: Double, top: Double, width: Double, height: Double, gap: Double,
                               hasPhoto: Bool) -> (photo: CGRect?, closeUp: CGRect) {
        let w = max(width, 0)
        let h = max(height, 0)
        guard hasPhoto else {
            return (nil, CGRect(x: x, y: top, width: w, height: h))
        }
        let g = min(max(gap, 0), w)
        let half = max((w - g) / 2, 0)
        let photo = CGRect(x: x, y: top, width: half, height: h)
        let close = CGRect(x: x + half + g, y: top, width: half, height: h)
        return (photo, close)
    }

    /// Column widths that share `total` in proportion to `weights` (negative weights count as zero; all zero
    /// shares equally).
    static func columns(_ weights: [Double], total: Double) -> [Double] {
        guard !weights.isEmpty else { return [] }
        let clean: [Double] = weights.map { ($0.isFinite && $0 > 0) ? $0 : 0 }
        let sum = clean.reduce(0, +)
        let t = max(total, 0)
        if sum <= 0 { return Array(repeating: t / Double(clean.count), count: clean.count) }
        return clean.map { t * $0 / sum }
    }

    /// The model's bounds grown to take in every point (pins sit on the surface, but a note added on a part of the
    /// model that is hidden in the report scene must still be in the overview). Invalid input bounds use the
    /// points alone; nil when there is nothing at all.
    static func bounds(lo: SIMD3<Float>, hi: SIMD3<Float>, including points: [SIMD3<Float>]) -> (lo: SIMD3<Float>, hi: SIMD3<Float>)? {
        let valid = lo.x <= hi.x && lo.y <= hi.y && lo.z <= hi.z
            && lo.x.isFinite && lo.y.isFinite && lo.z.isFinite && hi.x.isFinite && hi.y.isFinite && hi.z.isFinite
        var a: SIMD3<Float> = lo
        var b: SIMD3<Float> = hi
        var any = valid
        for p in points where p.x.isFinite && p.y.isFinite && p.z.isFinite {
            if any {
                a = simd_min(a, p)
                b = simd_max(b, p)
            } else {
                a = p
                b = p
                any = true
            }
        }
        if !any { return nil }
        return (a, b)
    }

    /// A point in CAD axes (metres) as text: "X 1.234 m · Y -5.678 m · Z 1.200 m".
    static func coordinateText(_ cad: SIMD3<Float>) -> String {
        let x = String(format: "%.3f", Double(cad.x))
        let y = String(format: "%.3f", Double(cad.y))
        let z = String(format: "%.3f", Double(cad.z))
        return "X " + x + " m · Y " + y + " m · Z " + z + " m"
    }
}
