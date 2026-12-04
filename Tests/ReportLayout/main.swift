// Checks the inspection report's layout logic (App/Sources/Export/ReportLayout.swift, plan F2). Built and run by CI:
//   swiftc -O App/Sources/Export/ReportLayout.swift Tests/ReportLayout/main.swift -o report-layout-test && ./report-layout-test

import Foundation
import CoreGraphics
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}
func near(_ a: Float, _ b: Float, _ tol: Float = 1e-3) -> Bool { abs(a - b) <= tol }
func near3(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ tol: Float = 1e-3) -> Bool { simd_length(a - b) <= tol }
func finite3(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }

print("Close-up camera")
do {
    // A pin on a wall facing +X: the camera stands 1.5 m out along +X and looks back at it.
    let pin = SIMD3<Float>(2, 1.2, -3)
    let cam = ReportLayout.closeUp(pin: pin, normal: SIMD3<Float>(4, 0, 0), aspect: 1.5)
    check(near3(cam.eye, SIMD3<Float>(3.5, 1.2, -3)), "eye is 1.5 m along the (normalised) normal")
    check(cam.target == pin, "looks at the pin")
    if let uv = cam.project(pin) {
        check(near(uv.x, 0.5) && near(uv.y, 0.5), "the pin is in the middle of the picture")
    } else {
        check(false, "the pin projects")
    }
    // A point above the pin is above the middle of the picture (up stays up).
    if let uv = cam.project(pin + SIMD3<Float>(0, 0.3, 0)) {
        check(uv.y < 0.5 && near(uv.x, 0.5), "up in the model is up in the picture")
    } else {
        check(false, "a point above the pin projects")
    }
    // Zero normal: the fallback direction, still 1.5 m away, everything finite.
    let zero = ReportLayout.closeUp(pin: pin, normal: .zero, aspect: 1.5)
    let fallback = pin + ReportLayout.fallbackDirection * ReportLayout.closeUpDistance
    check(near3(zero.eye, fallback), "zero normal uses the fallback direction")
    check(near(simd_distance(zero.eye, pin), 1.5), "zero normal: still 1.5 m from the pin")
    let nanNormal = ReportLayout.closeUp(pin: pin, normal: SIMD3<Float>(.nan, 0, 0), aspect: 1.5)
    check(finite3(nanNormal.eye), "a NaN normal gives a finite eye")
    // A pin on the floor: looking straight down, the basis is still defined and the pin is centred.
    let floor = ReportLayout.closeUp(pin: SIMD3<Float>(0, 0, 0), normal: SIMD3<Float>(0, 1, 0), aspect: 1)
    let b = floor.basis
    check(finite3(b.right) && finite3(b.up) && finite3(b.forward), "straight down: basis is finite")
    check(near(simd_length(b.right), 1) && near(simd_dot(b.right, b.up), 0), "straight down: basis is orthonormal")
    check(near(b.up.z, -1, 1e-2), "straight down: −Z is the top of the picture")
    if let uv = floor.project(SIMD3<Float>(0, 0, 0)) {
        check(near(uv.x, 0.5) && near(uv.y, 0.5), "straight down: pin is centred")
    } else {
        check(false, "straight down: pin projects")
    }
    // A point behind the camera does not project.
    check(cam.project(SIMD3<Float>(10, 1.2, -3)) == nil, "a point behind the camera gives nil")
}

print("Projection matches the field of view")
do {
    let cam = ReportCamera(eye: .zero, target: SIMD3<Float>(0, 0, -1), up: SIMD3<Float>(0, 1, 0), fovY: 90,
                           aspect: 2, near: 0.01, far: 100)
    // fovY 90: the top edge of the picture is 45° up; with aspect 2 the right edge is at x/z = 2.
    if let top = cam.project(SIMD3<Float>(0, 1, -1)) {
        check(near(top.y, 0) && near(top.x, 0.5), "45° up is the top edge")
    } else { check(false, "top edge projects") }
    if let right = cam.project(SIMD3<Float>(2, 0, -1)) {
        check(near(right.x, 1) && near(right.y, 0.5), "x/z = aspect is the right edge")
    } else { check(false, "right edge projects") }
    if let left = cam.project(SIMD3<Float>(-1, 0, -1)) {
        check(near(left.x, 0.25), "x/z = −1 is a quarter from the left")
    } else { check(false, "left point projects") }
}

print("Overview cameras")
do {
    let lo = SIMD3<Float>(-3, 0, -2)
    let hi = SIMD3<Float>(5, 2.6, 4)
    let corners: [SIMD3<Float>] = [
        SIMD3<Float>(lo.x, hi.y, lo.z), SIMD3<Float>(hi.x, hi.y, lo.z),
        SIMD3<Float>(lo.x, hi.y, hi.z), SIMD3<Float>(hi.x, hi.y, hi.z),
        SIMD3<Float>(lo.x, lo.y, lo.z), SIMD3<Float>(hi.x, lo.y, hi.z),
    ]
    let top = ReportLayout.topDown(lo: lo, hi: hi, aspect: 1.5)
    var inside = true
    for c in corners {
        guard let uv = top.project(c) else { inside = false; continue }
        if uv.x < 0 || uv.x > 1 || uv.y < 0 || uv.y > 1 { inside = false }
    }
    check(inside, "top view: every corner of the bounds is in the picture")
    if let a = top.project(SIMD3<Float>(0, 1, -2)), let b = top.project(SIMD3<Float>(0, 1, 4)) {
        check(a.y < b.y, "top view: −Z (the drawings' +Y) is toward the top")
    } else { check(false, "top view: points project") }
    if let a = top.project(SIMD3<Float>(-3, 1, 1)), let b = top.project(SIMD3<Float>(5, 1, 1)) {
        check(a.x < b.x, "top view: +X is to the right")
    } else { check(false, "top view: x points project") }

    let persp = ReportLayout.perspective(lo: lo, hi: hi, aspect: 0.8)
    var all = true
    for c in corners {
        guard let uv = persp.project(c) else { all = false; continue }
        if uv.x < 0 || uv.x > 1 || uv.y < 0 || uv.y > 1 { all = false }
    }
    check(all, "perspective: every corner of the bounds is in the picture (tall picture)")
    let cover = ReportLayout.perspective(lo: lo, hi: hi, aspect: 1.6, direction: ReportLayout.coverDirection)
    check(simd_distance(cover.eye, persp.eye) > 1, "cover view comes from another side")
    let zeroDir = ReportLayout.perspective(lo: lo, hi: hi, aspect: 1.6, direction: .zero)
    check(finite3(zeroDir.eye), "zero direction falls back to a finite eye")
    // A flat, tiny model still gives a usable camera.
    let tiny = ReportLayout.topDown(lo: .zero, hi: .zero, aspect: 1)
    check(finite3(tiny.eye) && tiny.eye.y > 0 && tiny.near < tiny.far, "point-sized model: camera above it")
}

print("Pagination")
do {
    // 10 rows of 10 points; 35 left on this page, 100 on each new page.
    let s = ReportLayout.split(count: 10, itemHeight: 10, firstRoom: 35, pageRoom: 100)
    check(s == [3, 7], "3 rows here, 7 on the next page (got \(s))")
    let t = ReportLayout.split(count: 25, itemHeight: 10, firstRoom: 5, pageRoom: 100)
    check(t == [0, 10, 10, 5], "nothing fits here: start a new page (got \(t))")
    check(ReportLayout.split(count: 0, itemHeight: 10, firstRoom: 100, pageRoom: 100).isEmpty, "no rows: no pages")
    let u = ReportLayout.split(count: 3, itemHeight: 500, firstRoom: 100, pageRoom: 100)
    check(u == [0, 1, 1, 1], "rows taller than a page still move on one per page (got \(u))")
    let v = ReportLayout.split(count: 4, itemHeight: 0, firstRoom: 10, pageRoom: 10)
    check(v == [4], "zero row height does not loop (got \(v))")
    let exact = ReportLayout.split(count: 4, itemHeight: 10, firstRoom: 40, pageRoom: 100)
    check(exact == [4], "rows that fill the room exactly stay on the page (got \(exact))")
    check(ReportLayout.split(count: 7, itemHeight: 10, firstRoom: 30, pageRoom: 20).reduce(0, +) == 7, "every row is placed once")

    check(!ReportLayout.needsNewPage(height: 50, y: 100, bottom: 200, pageTop: 50), "fits: no new page")
    check(ReportLayout.needsNewPage(height: 150, y: 100, bottom: 200, pageTop: 50), "does not fit: new page")
    check(!ReportLayout.needsNewPage(height: 500, y: 50, bottom: 200, pageTop: 50), "empty page: never another new page")
    check(!ReportLayout.needsNewPage(height: .nan, y: 100, bottom: 200, pageTop: 50), "NaN height: no new page")

    check(ReportLayout.lineCount(height: 36, lineHeight: 12) == 3, "36 points of 12-point lines is 3 lines")
    check(ReportLayout.lineCount(height: 0, lineHeight: 12) == 0, "no height: no lines")
    check(ReportLayout.lineCount(height: 10, lineHeight: 0) == 0, "zero line height: no lines")
}

print("Pictures")
do {
    let box = CGRect(x: 10, y: 20, width: 200, height: 100)
    let r = ReportLayout.aspectFit(CGSize(width: 400, height: 400), in: box)
    check(abs(r.width - 100) < 0.01 && abs(r.height - 100) < 0.01 && abs(r.midX - box.midX) < 0.01,
          "square in a wide box: as tall as the box, centred")
    let z = ReportLayout.aspectFit(CGSize(width: 0, height: 10), in: box)
    check(z.width == 0 && z.height == 0, "zero-size picture: zero rect, no division by zero")
    let zb = ReportLayout.aspectFit(CGSize(width: 10, height: 10), in: .zero)
    check(zb.width == 0 && zb.height == 0, "zero-size box: zero rect")

    if let p = ReportLayout.place(SIMD2<Float>(0.5, 0.25), in: box) {
        check(abs(p.x - 110) < 0.01 && abs(p.y - 45) < 0.01, "projected point placed in the picture's rect")
    } else { check(false, "inside point is placed") }
    check(ReportLayout.place(SIMD2<Float>(1.2, 0.5), in: box) == nil, "outside the picture: not placed")

    let size = ReportLayout.renderSize(for: CGSize(width: 523, height: 340))
    check(size.width == 1600 && abs(size.height - 1040) <= 1, "render is 1600 px wide with the box's shape (got \(size))")
    let bad = ReportLayout.renderSize(for: .zero)
    check(bad.width == 1600 && bad.height == 1200, "zero box: 4:3 render")
    let thin = ReportLayout.renderSize(for: CGSize(width: 500, height: 1))
    check(thin.height >= 200, "very wide box: height kept at least 200")

    let two = ReportLayout.noteImageBoxes(x: 36, top: 100, width: 523, height: 200, gap: 10, hasPhoto: true)
    if let photo = two.photo {
        check(abs(photo.width - 256.5) < 0.01 && abs(two.closeUp.minX - (36 + 256.5 + 10)) < 0.01,
              "photo left, close-up right, half each")
        check(abs(two.closeUp.maxX - (36 + 523)) < 0.01, "close-up ends at the right margin")
    } else { check(false, "photo box exists") }
    let one = ReportLayout.noteImageBoxes(x: 36, top: 100, width: 523, height: 250, gap: 10, hasPhoto: false)
    check(one.photo == nil && one.closeUp.width == 523, "no photo: close-up across the full width")

    let cols = ReportLayout.columns([1, 3], total: 400)
    check(cols == [100, 300], "columns share the width by weight")
    let flat = ReportLayout.columns([0, -1], total: 90)
    check(flat == [45, 45], "zero weights share equally")
}

print("Bounds and coordinates")
do {
    let grown = ReportLayout.bounds(lo: SIMD3<Float>(0, 0, 0), hi: SIMD3<Float>(1, 1, 1),
                                    including: [SIMD3<Float>(2, -1, 0.5)])
    check(grown?.lo == SIMD3<Float>(0, -1, 0) && grown?.hi == SIMD3<Float>(2, 1, 1), "pins grow the bounds")
    let onlyPins = ReportLayout.bounds(lo: SIMD3<Float>(1, 1, 1), hi: SIMD3<Float>(-1, -1, -1),
                                       including: [SIMD3<Float>(3, 3, 3)])
    check(onlyPins?.lo == SIMD3<Float>(3, 3, 3), "empty model: the pins alone")
    check(ReportLayout.bounds(lo: SIMD3<Float>(1, 1, 1), hi: SIMD3<Float>(-1, -1, -1), including: []) == nil,
          "nothing at all: nil")
    let text = ReportLayout.coordinateText(SIMD3<Float>(1.2345, -5.6, 0))
    check(text == "X 1.234 m · Y -5.600 m · Z 0.000 m" || text == "X 1.235 m · Y -5.600 m · Z 0.000 m",
          "coordinates as text (got \(text))")
}

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All report layout checks passed")
