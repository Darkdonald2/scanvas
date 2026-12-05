import Foundation
import UIKit
import SceneKit
import CoreText
import simd

// Plan F2: the inspection report, an A4 portrait PDF made with UIGraphicsPDFRenderer.
//
// Contents: cover (scan name, dates, place, the scan's own notes, an overview picture), a summary table of the pinned
// notes, an overview page (top view and perspective view with numbered pins), one block per note (number, title,
// severity, date, position, text that flows across pages, photo and a close-up of the model), then the saved
// measurements and the quantities.
//
// Pictures of the model are rendered off-screen with SceneKit from the scene the viewer shows in "Colour" shading
// (`ModelVideoMaker.scene`, which caps photo textures), one at a time inside an autorelease pool, and go into the PDF
// as JPEG. Pin numbers are drawn in 2D over each picture where `ReportCamera.project` puts them; the SceneKit camera
// is set from the same `ReportCamera`, so the two agree. Layout decisions that need no UIKit live in ReportLayout.swift.
//
// Runs on the caller's (background) thread. Page size and type sizes follow the drainage survey report (PipeExport):
// 595 × 842 points, 36 point margins, a small grey running header, 20 point title, 7.5 to 9 point tables and text.

enum InspectionReport {
    /// Scan kinds that have the 3D viewer, and so pinned notes.
    static func supports(_ kind: ScanKind) -> Bool {
        switch kind {
        case .room, .space, .object, .pipe: return true
        case .panorama, .tour: return false
        }
    }

    /// Everything besides the notes that the report needs from the scan's files. The mesh is read, used and let go
    /// here, before any picture is rendered.
    fileprivate struct Facts {
        var floor: Float = 0
        var quantities: ScanQuantities?
        var measurements: [SavedMeasurement] = []
    }

    private static func facts(kind: ScanKind, folder: URL) -> Facts {
        var f = Facts()
        f.measurements = SavedMeasurementFile.load(folder.appendingPathComponent(ProjectFile.measurements))
        switch kind {
        case .room:
            // Room plans: the floor is Y = 0 (as in the DXF and CSV exports).
            let plan: PlanModel? = (try? Data(contentsOf: folder.appendingPathComponent(ProjectFile.plan)))
                .flatMap { try? JSONDecoder().decode(PlanModel.self, from: $0) }
            f.floor = 0
            f.quantities = ScanQuantities.compute(kind: .room, plan: plan, mesh: nil, textured: nil)
        case .space:
            var mesh: MeshData? = try? MeshData(contentsOf: folder.appendingPathComponent(ProjectFile.mesh))
            if mesh == nil || mesh?.isEmpty == true {
                if let t = try? TexturedMesh(contentsOf: folder.appendingPathComponent(ProjectFile.textured)) {
                    var all = MeshData()
                    for page in t.pages { all.append(page.asMesh) }
                    all.append(t.untextured)
                    mesh = all
                }
            }
            if let m = mesh, !m.isEmpty {
                f.floor = m.floorHeight
                f.quantities = ScanQuantities.compute(kind: .space, plan: nil, mesh: m, textured: nil)
            }
        case .object:
            if let m = try? MeshData(contentsOf: folder.appendingPathComponent(ProjectFile.mesh)), !m.isEmpty {
                f.floor = m.floorHeight
            }
        case .pipe:
            // Pipe exports use the survey's floor (PLY / PTS); fall back to the mesh's.
            if let survey = try? PipeExport.load(folder) {
                f.floor = survey.floorY
            } else if let m = try? MeshData(contentsOf: folder.appendingPathComponent(ProjectFile.mesh)), !m.isEmpty {
                f.floor = m.floorHeight
            }
        case .panorama, .tour:
            break
        }
        return f
    }

    /// The model scene as the viewer builds it in colour (plus the pipes for a pipe survey). Nil when unreadable.
    private static func scene(kind: ScanKind, folder: URL) -> SCNScene? {
        switch kind {
        case .pipe:
            guard let base = ModelVideoMaker.scene(kind: .space, folder: folder) else { return nil }
            if let survey = try? PipeExport.load(folder) {
                base.rootNode.addChildNode(PipeGeometry.node(for: survey))
            }
            return base
        case .object:
            // Object Capture models are model.usdz; photo-made objects may only have mesh.bin.
            if let s = ModelVideoMaker.scene(kind: .object, folder: folder) { return s }
            return ModelVideoMaker.scene(kind: .space, folder: folder)
        default:
            return ModelVideoMaker.scene(kind: kind, folder: folder)
        }
    }

    /// The scene's model bounds in root coordinates (the model's stored coordinates). Nil for an empty scene.
    private static func modelBounds(_ scene: SCNScene) -> (lo: SIMD3<Float>, hi: SIMD3<Float>)? {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        let root = scene.rootNode
        for child in root.childNodes {
            let (a, b) = child.boundingBox
            if a.x > b.x || a.y > b.y || a.z > b.z { continue }
            for k in 0..<8 {
                let x: Float = (k & 1) == 0 ? a.x : b.x
                let y: Float = (k & 2) == 0 ? a.y : b.y
                let z: Float = (k & 4) == 0 ? a.z : b.z
                let p: SIMD3<Float> = child.simdConvertPosition(SIMD3<Float>(x, y, z), to: root)
                lo = simd_min(lo, p)
                hi = simd_max(hi, p)
            }
        }
        if lo.x > hi.x { return nil }
        return (lo, hi)
    }

    /// Writes the report to `url`. Background thread; `progress` gets short status texts.
    static func write(project: ScanProject, folder: URL, units: UnitSystem, to url: URL,
                      progress: @escaping (String) -> Void) throws {
        let notes = PinnedNoteFile.load(folder.appendingPathComponent(ProjectFile.pinnedNotes))
        progress(String(localized: "Reading the scan…"))
        let facts = Self.facts(kind: project.kind, folder: folder)
        progress(String(localized: "Preparing the model pictures…"))
        let scene = Self.scene(kind: project.kind, folder: folder)
        let sceneBounds = scene.flatMap { modelBounds($0) }
        let pinPoints: [SIMD3<Float>] = notes.map { $0.position }
        let emptyLo = SIMD3<Float>(repeating: 1)
        let emptyHi = SIMD3<Float>(repeating: -1)
        let bounds = ReportLayout.bounds(lo: sceneBounds?.lo ?? emptyLo, hi: sceneBounds?.hi ?? emptyHi, including: pinPoints)
        let renderer: ReportRenderer? = scene.flatMap { ReportRenderer(scene: $0) }

        var pins: [ReportPin] = []
        for (i, n) in notes.enumerated() {
            pins.append(ReportPin(number: i + 1, position: n.position, severity: n.severity))
        }

        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [kCGPDFContextTitle as String: project.name + " · Inspection report",
                               kCGPDFContextCreator as String: "Scanvas"]
        let pdf = UIGraphicsPDFRenderer(bounds: ReportPDF.page, format: format)
        try pdf.writePDF(to: url) { ctx in
            let doc = ReportPDF(ctx: ctx, title: project.name)
            let input = ReportInput(project: project, folder: folder, units: units, notes: notes, pins: pins,
                                    facts: facts, bounds: bounds, renderer: renderer)
            progress(String(localized: "Rendering the overview…"))
            cover(doc, input)
            summary(doc, input)
            overview(doc, input)
            for (i, n) in notes.enumerated() {
                progress(String(localized: "Note \(i + 1) of \(notes.count)…"))
                autoreleasepool {
                    noteBlock(doc, input, note: n, number: i + 1)
                }
            }
            progress(String(localized: "Measurements and quantities…"))
            measurements(doc, input)
            quantities(doc, input)
        }
        renderer?.release()
    }

    // MARK: Sections

    fileprivate struct ReportInput {
        var project: ScanProject
        var folder: URL
        var units: UnitSystem
        var notes: [PinnedNote]
        var pins: [ReportPin]
        var facts: Facts
        var bounds: (lo: SIMD3<Float>, hi: SIMD3<Float>)?
        var renderer: ReportRenderer?
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private static func dateText(_ d: Date) -> String { dateFormatter.string(from: d) }

    private static func severityCounts(_ notes: [PinnedNote]) -> String {
        var parts: [String] = []
        for s in [NoteSeverity.major, .minor, .info] {
            let n = notes.filter { $0.severity == s }.count
            if n > 0 { parts.append("\(n) " + s.title) }
        }
        return parts.joined(separator: ", ")
    }

    private static func cover(_ doc: ReportPDF, _ input: ReportInput) {
        doc.newPage()
        doc.line(input.project.name, size: 20, weight: .bold)
        doc.line("Inspection report", size: 13, weight: .semibold, color: .darkGray)
        doc.y += 6
        var info: [String] = []
        info.append("Scanned: " + dateText(input.project.created))
        info.append("Report made: " + dateText(Date()))
        let place = (input.project.place ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !place.isEmpty { info.append("Place: " + place) }
        info.append("Scan type: " + input.project.kind.title)
        var notesLine = "Pinned notes: \(input.notes.count)"
        let counts = severityCounts(input.notes)
        if !counts.isEmpty { notesLine += " (" + counts + ")" }
        info.append(notesLine)
        info.append("Saved measurements: \(input.facts.measurements.count)")
        for s in info { doc.line(s, size: 10, color: .darkGray) }
        doc.y += 10

        // The cover picture: the model from the opposite corner to the overview page's perspective, no pins.
        let room = doc.bottom - doc.y
        let notesText = (input.project.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let reserve: CGFloat = notesText.isEmpty ? 0 : 80
        let height = min(340, max(0, room - reserve))
        if height > 120 {
            let box = CGRect(x: doc.left, y: doc.y, width: doc.width, height: height)
            autoreleasepool {
                let cam = camera(.cover, input: input, box: box.size)
                let image = render(input, cam, box: box.size)
                _ = doc.picture(image, in: box)
            }
            doc.y = box.maxY + 12
        }
        if !notesText.isEmpty {
            doc.ensure(40)
            doc.line("Notes on this scan", size: 11, weight: .bold)
            doc.y += 2
            doc.flow(notesText, size: 9.5, color: .black)
        }
    }

    private static func summary(_ doc: ReportPDF, _ input: ReportInput) {
        doc.y += 14
        doc.ensure(60)
        doc.line("Notes", size: 14, weight: .bold)
        doc.y += 2
        if input.notes.isEmpty {
            doc.line("No notes were pinned on this scan.", size: 9, color: .darkGray)
            return
        }
        let widths = doc.columnWidths([28, 300, 70, 125])
        var rows: [[String]] = []
        for (i, n) in input.notes.enumerated() {
            rows.append(["\(i + 1)", n.displayTitle(number: i + 1), n.severity.title, dateText(n.date)])
        }
        doc.table(header: ["#", "Title", "Severity", "Date"], rows: rows, widths: widths) { r, c in
            guard c == 2, r < input.notes.count else { return nil }
            return severityUIColor(input.notes[r].severity)
        }
    }

    private static func overview(_ doc: ReportPDF, _ input: ReportInput) {
        doc.newPage()
        doc.line("Overview", size: 14, weight: .bold)
        doc.y += 2
        let captionH: CGFloat = 16
        let gap: CGFloat = 14
        let free = doc.bottom - doc.y - 2 * captionH - gap
        let each = max(120, free / 2)
        let views: [(ReportView, String)] = [
            (.top, "Top view. The top of the picture is the drawings' +Y direction."),
            (.perspective, "Perspective view."),
        ]
        for (view, caption) in views {
            doc.ensure(each + captionH)
            doc.line(caption, size: 8.5, color: .darkGray)
            let box = CGRect(x: doc.left, y: doc.y, width: doc.width, height: each)
            autoreleasepool {
                let cam = camera(view, input: input, box: box.size)
                let image = render(input, cam, box: box.size)
                let drawn = doc.picture(image, in: box)
                if image != nil, let cam, let drawn {
                    doc.pins(input.pins, camera: cam, in: drawn, radius: 7, highlight: nil)
                }
            }
            doc.y = box.maxY + gap
        }
    }

    private static func noteBlock(_ doc: ReportPDF, _ input: ReportInput, note: PinnedNote, number: Int) {
        let hasPhoto = photoURL(note, folder: input.folder) != nil
        let imageH: CGFloat = hasPhoto ? 200 : 250
        // Keep the heading with at least a few lines of text (or the pictures when there is no text).
        doc.y += 10
        doc.ensure(note.text.isEmpty ? 70 + imageH : 110)
        doc.rule()
        doc.y += 8

        // Number badge, title.
        let badge: CGFloat = 20
        let colour = severityUIColor(note.severity)
        doc.badge(number, centre: CGPoint(x: doc.left + badge / 2, y: doc.y + badge / 2), radius: badge / 2,
                  colour: colour, ring: false)
        let titleX = doc.left + badge + 8
        doc.text(note.displayTitle(number: number), x: titleX, y: doc.y + 2, width: doc.width - badge - 8,
                 size: 13, weight: .bold)
        doc.y += badge + 6

        // Severity tag, date.
        let tagW = doc.tag(note.severity.title, x: doc.left, y: doc.y, colour: colour)
        doc.text(dateText(note.date), x: doc.left + tagW + 8, y: doc.y + 1, width: doc.width - tagW - 8,
                 size: 9, color: .darkGray)
        doc.y += 16

        // Position in the exports' CAD axes and floor.
        let cad: SIMD3<Float> = MeshData.toCAD(note.position, floor: input.facts.floor)
        doc.line("Position: " + ReportLayout.coordinateText(cad), size: 8.5, color: .darkGray)
        doc.y += 4

        if !note.text.isEmpty {
            doc.flow(note.text, size: 9.5, color: .black)
            doc.y += 6
        }

        // Photo and close-up.
        doc.ensure(imageH + 16)
        let boxes = ReportLayout.noteImageBoxes(x: Double(doc.left), top: Double(doc.y), width: Double(doc.width),
                                                height: Double(imageH), gap: 10, hasPhoto: hasPhoto)
        if let photoBox = boxes.photo {
            autoreleasepool {
                let image = photo(note, folder: input.folder)
                _ = doc.picture(image, in: photoBox, missing: "Photo not readable")
            }
        }
        let closeBox = boxes.closeUp
        autoreleasepool {
            let cam = closeUpCamera(input, note: note, box: closeBox.size)
            let image = render(input, cam, box: closeBox.size)
            let drawn = doc.picture(image, in: closeBox)
            if image != nil, let cam, let drawn {
                doc.pins(input.pins, camera: cam, in: drawn, radius: 6, highlight: number)
            }
        }
        doc.y = closeBox.maxY + 3
        if let photoBox = boxes.photo {
            doc.text("Photo", x: photoBox.minX, y: doc.y, width: photoBox.width, size: 7.5, color: .gray)
        }
        doc.text("Close-up of the model, about 1.5 m from the note", x: closeBox.minX, y: doc.y, width: closeBox.width,
                 size: 7.5, color: .gray)
        doc.y += 12
    }

    private static func measurements(_ doc: ReportPDF, _ input: ReportInput) {
        doc.newPage()
        doc.line("Saved measurements", size: 14, weight: .bold)
        let list = input.facts.measurements
        if list.isEmpty {
            doc.line("No saved measurements.", size: 9, color: .darkGray)
        } else {
            doc.line("Points in metres: X right, Y forward, Z up from the floor (the same axes as the DXF and CSV exports).",
                     size: 8.5, color: .darkGray)
            doc.y += 2
            let widths = doc.columnWidths([22, 120, 48, 60, 136, 136])
            var rows: [[String]] = []
            for (i, m) in list.enumerated() {
                let a: SIMD3<Float> = MeshData.toCAD(m.a, floor: input.facts.floor)
                let b: SIMD3<Float> = MeshData.toCAD(m.b, floor: input.facts.floor)
                let kind = m.kind == .height ? "Height" : "Distance"
                rows.append(["\(i + 1)", m.title(number: i + 1), kind, input.units.length(m.length), point(a), point(b)])
            }
            doc.table(header: ["#", "Name", "Kind", "Length", "From (X, Y, Z)", "To (X, Y, Z)"], rows: rows,
                      widths: widths, colour: nil)
        }
    }

    private static func point(_ p: SIMD3<Float>) -> String {
        let x = String(format: "%.3f", Double(p.x))
        let y = String(format: "%.3f", Double(p.y))
        let z = String(format: "%.3f", Double(p.z))
        return x + ", " + y + ", " + z
    }

    private static func quantities(_ doc: ReportPDF, _ input: ReportInput) {
        doc.y += 16
        doc.ensure(60)
        doc.line("Quantities", size: 14, weight: .bold)
        guard let q = input.facts.quantities else {
            doc.line("Not available for this scan.", size: 9, color: .darkGray)
            return
        }
        let items = q.items(input.units)
        let widths = doc.columnWidths([300, 223])
        let rows: [[String]] = items.map { [$0.name, $0.value] }
        doc.table(header: ["Quantity", "Value"], rows: rows, widths: widths, colour: nil)
        doc.y += 4
        switch q {
        case .room(let r):
            var note = "From the room plan. Wall area is one face of each wall, less doors, windows and openings. Volume is floor area × ceiling height."
            if let f = r.floorNote { note = f + ". " + note }
            doc.flow(note, size: 8, color: .darkGray)
        case .space:
            doc.flow("All approximate, from the scanned surface. Floor area counts level surfaces within 15 cm of the floor, so floor hidden under furniture is left out. Volume is only measured when the scan is closed.",
                     size: 8, color: .darkGray)
        }
    }

    // MARK: Pictures

    fileprivate enum ReportView { case cover, top, perspective }

    private static func camera(_ view: ReportView, input: ReportInput, box: CGSize) -> ReportCamera? {
        guard let b = input.bounds else { return nil }
        let size = ReportLayout.renderSize(for: box)
        let aspect = Float(size.width) / Float(max(1, size.height))
        switch view {
        case .top:
            return ReportLayout.topDown(lo: b.lo, hi: b.hi, aspect: aspect)
        case .perspective:
            return ReportLayout.perspective(lo: b.lo, hi: b.hi, aspect: aspect)
        case .cover:
            return ReportLayout.perspective(lo: b.lo, hi: b.hi, aspect: aspect, direction: ReportLayout.coverDirection)
        }
    }

    private static func closeUpCamera(_ input: ReportInput, note: PinnedNote, box: CGSize) -> ReportCamera? {
        guard input.renderer != nil else { return nil }
        let size = ReportLayout.renderSize(for: box)
        let aspect = Float(size.width) / Float(max(1, size.height))
        return ReportLayout.closeUp(pin: note.position, normal: note.normal, aspect: aspect)
    }

    /// One render at about 1600 px wide, as a JPEG-backed image (small in the PDF). Nil without a model or Metal.
    private static func render(_ input: ReportInput, _ cam: ReportCamera?, box: CGSize) -> UIImage? {
        guard let renderer = input.renderer, let cam else { return nil }
        let size = ReportLayout.renderSize(for: box)
        return renderer.render(cam, width: size.width, height: size.height)
    }

    private static func photoURL(_ note: PinnedNote, folder: URL) -> URL? {
        guard let name = note.photo, PinnedNote.isPlainFileName(name) else { return nil }
        let url = folder.appendingPathComponent(ProjectFile.notePhotos, isDirectory: true).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The note's photo, at most 1400 px, as a JPEG-backed image. Nil when missing or unreadable.
    private static func photo(_ note: PinnedNote, folder: URL) -> UIImage? {
        guard let url = photoURL(note, folder: folder), let data = try? Data(contentsOf: url) else { return nil }
        guard let small = NotePhoto.downscaled(data, maxPixel: 1400) else { return nil }
        guard let jpeg = small.jpegData(compressionQuality: 0.72) else { return nil }
        return UIImage(data: jpeg)
    }

    static func severityUIColor(_ s: NoteSeverity) -> UIColor {
        let c = s.rgb
        return UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
    }
}

/// A numbered pin to draw over a render.
fileprivate struct ReportPin {
    var number: Int
    var position: SIMD3<Float>
    var severity: NoteSeverity
}

// MARK: - Off-screen renderer

/// One SceneKit renderer and camera for every picture in the report. Not thread-safe; used on one thread.
fileprivate final class ReportRenderer {
    private let renderer: SCNRenderer
    private let scene: SCNScene
    private let node = SCNNode()
    private let camera = SCNCamera()
    private let walls: [WallNode]

    init?(scene: SCNScene) {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        self.scene = scene
        renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.autoenablesDefaultLighting = true
        scene.background.contents = UIColor(white: 0.93, alpha: 1)
        camera.projectionDirection = .vertical
        camera.categoryBitMask = -1
        node.camera = camera
        scene.rootNode.addChildNode(node)
        renderer.pointOfView = node
        walls = scene.rootNode.childNodes.compactMap { $0 as? WallNode }
    }

    /// Renders the scene from `cam` at `width` × `height` pixels and returns it as a JPEG-backed image.
    func render(_ cam: ReportCamera, width: Int, height: Int) -> UIImage? {
        guard width > 0, height > 0 else { return nil }
        let b = cam.basis
        let back: SIMD3<Float> = -b.forward
        let rotation = simd_float3x3(columns: (b.right, b.up, back))
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        // The camera is the root's child and the root is never moved, so root coordinates are the model's.
        node.simdPosition = cam.eye
        node.simdOrientation = simd_quatf(rotation)
        camera.fieldOfView = CGFloat(cam.fovY)
        camera.zNear = Double(max(cam.near, 0.005))
        camera.zFar = Double(max(cam.far, cam.near + 1))
        // Room walls between the camera and the room are hidden, as in the viewer's outside view.
        let eye: SIMD3<Float> = cam.eye
        for wall in walls {
            let hide = simd_dot(eye - wall.center, wall.outward) > 0
            if wall.isHidden != hide { wall.isHidden = hide }
        }
        SCNTransaction.commit()
        SCNTransaction.flush()
        let size = CGSize(width: width, height: height)
        let image = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        guard let jpeg = image.jpegData(compressionQuality: 0.8) else { return nil }
        return UIImage(data: jpeg)
    }

    /// Takes the camera back out of the scene.
    func release() {
        node.removeFromParentNode()
    }
}

// MARK: - PDF drawing

/// Page state and drawing helpers for the report: A4 portrait, a running header, text, tables and pictures.
fileprivate final class ReportPDF {
    static let page = CGRect(x: 0, y: 0, width: 595, height: 842)
    let margin: CGFloat = 36
    let ctx: UIGraphicsPDFRendererContext
    let title: String
    var y: CGFloat = 0
    private(set) var pageNumber = 0
    /// Where content starts on a page, below the running header.
    private(set) var pageTop: CGFloat = 0

    var left: CGFloat { margin }
    var width: CGFloat { Self.page.width - 2 * margin }
    var bottom: CGFloat { Self.page.height - margin }

    init(ctx: UIGraphicsPDFRendererContext, title: String) {
        self.ctx = ctx
        self.title = title
    }

    func newPage() {
        ctx.beginPage()
        pageNumber += 1
        y = margin
        text(title + " · Inspection report", x: left, y: y, width: width - 60, size: 8, color: .gray)
        let pageText = "Page \(pageNumber)"
        text(pageText, x: Self.page.width - margin - 60, y: y, width: 60, size: 8, color: .gray, alignment: .right)
        y += 8 * 1.45 + 6
        pageTop = y
    }

    /// Starts a new page when `height` more does not fit (and the page is not empty already).
    func ensure(_ height: CGFloat) {
        if ReportLayout.needsNewPage(height: Double(height), y: Double(y), bottom: Double(bottom), pageTop: Double(pageTop)) {
            newPage()
        }
    }

    func columnWidths(_ weights: [Double]) -> [CGFloat] {
        ReportLayout.columns(weights, total: Double(width)).map { CGFloat($0) }
    }

    private func attributes(size: CGFloat, weight: UIFont.Weight, color: UIColor,
                            alignment: NSTextAlignment = .left) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        style.alignment = alignment
        let font = UIFont.systemFont(ofSize: max(size, 1), weight: weight)
        let ctColour = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        return [.font: font, .foregroundColor: color, ctColour: color.cgColor, .paragraphStyle: style]
    }

    /// One line of text at (x, y), cut short with "…" when wider than `width`.
    func text(_ s: String, x: CGFloat, y: CGFloat, width: CGFloat, size: CGFloat, weight: UIFont.Weight = .regular,
              color: UIColor = .black, alignment: NSTextAlignment = .left) {
        guard width > 1 else { return }
        var attrs = attributes(size: size, weight: weight, color: color, alignment: alignment)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        attrs[.paragraphStyle] = style
        let str = NSAttributedString(string: s, attributes: attrs)
        let rect = CGRect(x: x, y: y, width: width, height: size * 1.4)
        str.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
    }

    /// One line across the content width, then moves down.
    func line(_ s: String, size: CGFloat, weight: UIFont.Weight = .regular, color: UIColor = .black) {
        ensure(size * 1.45)
        text(s, x: left, y: y, width: width, size: size, weight: weight, color: color)
        y += size * 1.45
    }

    /// A thin grey rule across the content width.
    func rule() {
        let cg = ctx.cgContext
        cg.setStrokeColor(UIColor(white: 0.82, alpha: 1).cgColor)
        cg.setLineWidth(0.5)
        cg.move(to: CGPoint(x: left, y: y))
        cg.addLine(to: CGPoint(x: left + width, y: y))
        cg.strokePath()
    }

    /// Wrapped text across the content width that continues on new pages as needed (Core Text frames).
    func flow(_ s: String, size: CGFloat, color: UIColor) {
        guard !s.isEmpty else { return }
        let str = NSAttributedString(string: s, attributes: attributes(size: size, weight: .regular, color: color))
        let setter = CTFramesetterCreateWithAttributedString(str as CFAttributedString)
        let total = str.length
        var start = 0
        var guardCount = 0
        let lineH = size * 1.3
        while start < total && guardCount < 10_000 {
            guardCount += 1
            if bottom - y < lineH * 1.5 {
                if y > pageTop + 0.5 { newPage(); continue }
                break
            }
            let room = bottom - y
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: room), transform: nil)
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: start, length: 0), path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            if visible.length <= 0 {
                if y > pageTop + 0.5 { newPage(); continue }
                break
            }
            let used = CTFramesetterSuggestFrameSizeWithConstraints(
                setter, CFRange(location: start, length: visible.length), nil,
                CGSize(width: width, height: CGFloat.greatestFiniteMagnitude), nil)
            let cg = ctx.cgContext
            cg.saveGState()
            // Core Text draws with Y up from the bottom of the path; flip around this frame.
            cg.translateBy(x: left, y: y + room)
            cg.scaleBy(x: 1, y: -1)
            cg.textMatrix = .identity
            CTFrameDraw(frame, cg)
            cg.restoreGState()
            let usedH = used.height.isFinite ? min(max(used.height, 0), room) : room
            y += usedH
            start += visible.length
            if start < total { newPage() }
        }
    }

    /// A table with a shaded header row, repeated at the top of every page it runs onto. `colour` may give a cell
    /// (row, column) its own text colour.
    func table(header: [String], rows: [[String]], widths: [CGFloat],
               colour: ((Int, Int) -> UIColor?)?) {
        let size: CGFloat = 7.5
        let rowH: CGFloat = size * 1.9
        ensure(rowH * 2)
        let counts = ReportLayout.split(count: rows.count, itemHeight: Double(rowH),
                                        firstRoom: Double(bottom - y - rowH),
                                        pageRoom: Double(bottom - pageTop - rowH))
        var start = 0
        if counts.isEmpty {
            row(header, widths: widths, size: size, height: rowH, bold: true, shade: true, rowIndex: nil, colour: nil)
            return
        }
        for (k, n) in counts.enumerated() {
            if k > 0 { newPage() }
            if n <= 0 { continue }
            row(header, widths: widths, size: size, height: rowH, bold: true, shade: true, rowIndex: nil, colour: nil)
            let end = min(rows.count, start + n)
            for r in start..<end {
                row(rows[r], widths: widths, size: size, height: rowH, bold: false, shade: false, rowIndex: r,
                    colour: colour)
            }
            start = end
        }
    }

    private func row(_ cells: [String], widths: [CGFloat], size: CGFloat, height: CGFloat, bold: Bool, shade: Bool,
                     rowIndex: Int?, colour: ((Int, Int) -> UIColor?)?) {
        let cg = ctx.cgContext
        if shade {
            cg.setFillColor(UIColor(white: 0.93, alpha: 1).cgColor)
            cg.fill(CGRect(x: left - 2, y: y, width: width + 4, height: height))
        } else {
            cg.setStrokeColor(UIColor(white: 0.9, alpha: 1).cgColor)
            cg.setLineWidth(0.4)
            cg.move(to: CGPoint(x: left, y: y + height))
            cg.addLine(to: CGPoint(x: left + width, y: y + height))
            cg.strokePath()
        }
        var x = left
        let ty = y + (height - size * 1.3) / 2
        for (c, cell) in cells.enumerated() {
            let w: CGFloat = c < widths.count ? widths[c] : 0
            if w <= 3 { x += w; continue }
            var tint: UIColor = .black
            if let rowIndex, let colour, let custom = colour(rowIndex, c) { tint = custom }
            text(cell, x: x, y: ty, width: w - 4, size: size, weight: bold ? .semibold : .regular, color: tint)
            x += w
        }
        y += height
    }

    /// A picture fitted (keeping its shape) into `box`, with a thin frame. A missing picture leaves a grey box with
    /// `missing` written in it. Returns where the picture was drawn (nil when there was none).
    func picture(_ image: UIImage?, in box: CGRect, missing: String = "Picture of the model not available") -> CGRect? {
        let cg = ctx.cgContext
        guard box.width > 2, box.height > 2 else { return nil }
        var drawn: CGRect?
        if let image, image.size.width > 0, image.size.height > 0 {
            let r = ReportLayout.aspectFit(image.size, in: box)
            if r.width > 0 && r.height > 0 {
                image.draw(in: r)
                drawn = r
            }
        }
        if drawn == nil {
            cg.setFillColor(UIColor(white: 0.95, alpha: 1).cgColor)
            cg.fill(box)
            let ty = box.midY - 6
            text(missing, x: box.minX + 6, y: ty, width: box.width - 12, size: 8.5, color: .gray, alignment: .center)
        }
        cg.setStrokeColor(UIColor(white: 0.8, alpha: 1).cgColor)
        cg.setLineWidth(0.5)
        cg.stroke(drawn ?? box)
        return drawn
    }

    /// Numbered pins over a picture drawn in `rect`, at the points `camera` projects them to. Pins outside the
    /// picture are left out. `highlight` draws that note's pin larger with a white ring, on top.
    func pins(_ list: [ReportPin], camera: ReportCamera, in rect: CGRect, radius: CGFloat, highlight: Int?) {
        let cg = ctx.cgContext
        cg.saveGState()
        cg.clip(to: rect)
        var top: (ReportPin, CGPoint)?
        for p in list {
            guard let uv = camera.project(p.position), let pt = ReportLayout.place(uv, in: rect) else { continue }
            if p.number == highlight {
                top = (p, pt)
                continue
            }
            badge(p.number, centre: pt, radius: radius, colour: InspectionReport.severityUIColor(p.severity), ring: false)
        }
        if let t = top {
            let colour = InspectionReport.severityUIColor(t.0.severity)
            badge(t.0.number, centre: t.1, radius: radius * 1.5, colour: colour, ring: true)
        }
        cg.restoreGState()
    }

    /// A filled circle with a white number, outlined in white.
    func badge(_ number: Int, centre: CGPoint, radius: CGFloat, colour: UIColor, ring: Bool) {
        guard radius > 0, centre.x.isFinite, centre.y.isFinite else { return }
        let cg = ctx.cgContext
        let r = CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
        if ring {
            cg.setFillColor(UIColor.white.cgColor)
            cg.fillEllipse(in: r.insetBy(dx: -2, dy: -2))
        }
        cg.setFillColor(colour.cgColor)
        cg.fillEllipse(in: r)
        cg.setStrokeColor(UIColor.white.cgColor)
        cg.setLineWidth(max(0.8, radius * 0.12))
        cg.strokeEllipse(in: r)
        let digits = String(number).count
        let shrink: CGFloat = digits > 2 ? 0.75 : 1
        let size = radius * 1.05 * shrink
        let ty = centre.y - size * 0.62
        text(String(number), x: r.minX - 4, y: ty, width: r.width + 8, size: size, weight: .bold, color: .white,
             alignment: .center)
    }

    /// A rounded severity tag at (x, y); returns its width.
    func tag(_ s: String, x: CGFloat, y: CGFloat, colour: UIColor) -> CGFloat {
        let size: CGFloat = 8
        let attrs = attributes(size: size, weight: .bold, color: .white)
        let str = NSAttributedString(string: s, attributes: attrs)
        let textW = ceil(str.size().width)
        let w = max(24, textW + 12)
        let h: CGFloat = 13
        let rect = CGRect(x: x, y: y, width: w, height: h)
        let cg = ctx.cgContext
        cg.setFillColor(colour.cgColor)
        cg.addPath(UIBezierPath(roundedRect: rect, cornerRadius: h / 2).cgPath)
        cg.fillPath()
        text(s, x: x, y: y + (h - size * 1.3) / 2, width: w, size: size, weight: .bold, color: .white, alignment: .center)
        return w
    }
}
