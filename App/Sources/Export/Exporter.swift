import Foundation
import simd

enum ExportFormat: String, CaseIterable, Identifiable {
    case pipeReport, pipeDXF, pipeIFC, pipeCSV, pipePNG
    case dxfPlan, dxf3D, ifc, pdfPlan, pngPlan, obj, usdz, roomPlanUSDZ, glb, stl, ply, pts, xyz, e57, csv
    case tourWeb
    /// Plan F2: pinned notes with photos and close-ups, measurements and quantities (InspectionReport.swift).
    case inspectionPDF

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dxfPlan: return String(localized: "Floor plan · DXF")
        case .dxf3D: return String(localized: "3D model · DXF")
        case .ifc: return String(localized: "BIM model · IFC")
        case .pdfPlan: return String(localized: "Floor plan · PDF")
        case .pngPlan: return String(localized: "Floor plan · PNG")
        case .obj: return String(localized: "Mesh · OBJ")
        case .usdz: return String(localized: "Mesh · USDZ")
        case .roomPlanUSDZ: return String(localized: "RoomPlan model · USDZ")
        case .glb: return String(localized: "Mesh · GLB (glTF)")
        case .stl: return String(localized: "Mesh · STL")
        case .ply: return String(localized: "Mesh · PLY")
        case .pts: return String(localized: "Point cloud · PTS")
        case .xyz: return String(localized: "Point cloud · XYZ")
        case .e57: return String(localized: "Point cloud · E57")
        case .csv: return String(localized: "Measurements · CSV")
        case .pipeReport: return String(localized: "Survey report · PDF")
        case .pipeDXF: return String(localized: "Pipe drawing · DXF")
        case .pipeIFC: return String(localized: "Pipes · IFC (Revit)")
        case .pipeCSV: return String(localized: "Pipe schedule · CSV")
        case .pipePNG: return String(localized: "Pipe plan · PNG")
        case .tourWeb: return String(localized: "Web tour (zip)")
        case .inspectionPDF: return String(localized: "Inspection report (PDF)")
        }
    }

    var detail: String {
        switch self {
        case .dxfPlan: return String(localized: "AutoCAD, Revit (Import CAD). Walls, doors, windows, furniture, dimensions on layers.")
        case .dxf3D: return String(localized: "AutoCAD / Revit 3D faces, one layer per part.")
        case .ifc: return String(localized: "Revit (Open or Link IFC), ArchiCAD, BIM viewers.")
        case .pdfPlan: return String(localized: "Printable plan with dimensions and area.")
        case .pngPlan: return String(localized: "Plan image for messages and docs.")
        case .obj: return String(localized: "Revit 2024+, SketchUp, Blender, 3ds Max, Rhino. Photo-textured scans export as a zip with textures.")
        case .usdz: return String(localized: "iPhone Quick Look, Reality Composer, AR.")
        case .roomPlanUSDZ: return String(localized: "Apple's own parametric room model.")
        case .glb: return String(localized: "Web viewers, Blender, Unity, Unreal.")
        case .stl: return String(localized: "3D printing, Fusion, Rhino.")
        case .ply: return String(localized: "CloudCompare, MeshLab, Blender (with colours).")
        case .pts: return String(localized: "Autodesk ReCap → RCP for AutoCAD / Revit point clouds.")
        case .xyz: return String(localized: "Any point-cloud tool.")
        case .e57: return String(localized: "Autodesk ReCap, CloudCompare and other point-cloud tools (ASTM E57, with colours). Always in metres, whatever the CAD units.")
        case .csv: return String(localized: "Wall lengths, heights, openings, areas, volume and saved measurements for Excel.")
        case .pipeReport: return String(localized: "Plan with flow arrows and falls, run and segment tables, invert levels, and photos with the pipes drawn on.")
        case .pipeDXF: return String(localized: "AutoCAD: one layer per system (P-WP, P-SP…), 2D polylines, 3D polylines at true levels, fittings, labels, invert levels.")
        case .pipeIFC: return String(localized: "Revit / BIM: each segment as a pipe (IfcFlowSegment) with size, fall and invert levels, grouped by system.")
        case .pipeCSV: return String(localized: "Every point with X, Y, level, invert, chainage and the fall to the next point.")
        case .pipePNG: return String(localized: "Plan image for messages.")
        case .tourWeb: return String(localized: "A web page with every stitched stop, the floor arrows and a map. Unzip it and open index.html in any browser, or put the folder on any website. Nothing is sent anywhere.")
        case .inspectionPDF: return String(localized: "Every pinned note with its photo, a close-up of the model and its position; overview pictures with numbered pins; saved measurements and quantities.")
        }
    }

    var fileExtension: String {
        switch self {
        case .dxfPlan, .dxf3D: return "dxf"
        case .ifc: return "ifc"
        case .pdfPlan: return "pdf"
        case .pngPlan: return "png"
        case .obj: return "obj"
        case .usdz, .roomPlanUSDZ: return "usdz"
        case .glb: return "glb"
        case .stl: return "stl"
        case .ply: return "ply"
        case .pts: return "pts"
        case .xyz: return "xyz"
        case .e57: return "e57"
        case .csv, .pipeCSV: return "csv"
        case .pipeReport: return "pdf"
        case .pipeDXF: return "dxf"
        case .pipeIFC: return "ifc"
        case .pipePNG: return "png"
        case .tourWeb: return "zip"
        case .inspectionPDF: return "pdf"
        }
    }

    var suffix: String {
        switch self {
        case .dxfPlan: return "-plan"
        case .dxf3D: return "-3d"
        case .pdfPlan, .pngPlan: return "-plan"
        case .roomPlanUSDZ: return "-roomplan"
        case .pts, .xyz, .e57: return "-points"
        case .pipeReport: return "-report"
        case .pipeDXF, .pipeIFC: return "-pipes"
        case .pipeCSV: return "-schedule"
        case .pipePNG: return "-plan"
        case .tourWeb: return "-web"
        case .inspectionPDF: return "-inspection"
        default: return ""
        }
    }

    static func available(for kind: ScanKind, hasRoomPlanUSDZ: Bool) -> [ExportFormat] {
        switch kind {
        case .room:
            return allCases.filter { $0 != .tourWeb && ($0 != .roomPlanUSDZ || hasRoomPlanUSDZ) }
        case .space:
            return [.dxfPlan, .dxf3D, .ifc, .pdfPlan, .pngPlan, .obj, .usdz, .glb, .stl, .ply, .pts, .xyz, .e57, .csv, .inspectionPDF]
        case .object:
            return [.usdz, .obj, .glb, .stl, .ply, .dxf3D, .ifc, .pts, .xyz, .e57, .csv, .inspectionPDF]
        case .pipe:
            return [.pipeReport, .pipeDXF, .pipeIFC, .pipeCSV, .pipePNG, .obj, .usdz, .glb, .ply, .pts, .e57, .inspectionPDF]
        case .panorama:
            return []          // shared straight from its own page
        case .tour:
            return [.tourWeb]
        }
    }

    static let defaults: Set<ExportFormat> = [.dxfPlan, .ifc, .obj]
    static let pipeDefaults: Set<ExportFormat> = [.pipeReport, .pipeDXF, .pipeIFC]
}

struct ExportOptions {
    var unit: CADUnit = .millimetres
    var displayUnits: UnitSystem = .metric
    /// Vertex-cluster size in metres for meshes (0 = full detail).
    var simplify: Float = 0
    /// Height above the floor of the plan section for spaces.
    var sectionHeight: Float = 1.2
    var colorByClass = false
    var splitByClass = true
}

enum Exporter {
    /// Writes every requested format into Documents/Exports/<project name>/ and returns the files.
    static func export(project: ScanProject, folder: URL, formats: Set<ExportFormat>, options: ExportOptions,
                       progress: @escaping (String) -> Void) throws -> [URL] {
        let fm = FileManager.default
        let safeName = project.name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
        let outDir = ProjectStore.exportsRoot.appendingPathComponent(safeName, isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        // Plan F2: the inspection report reads the project folder itself (any kind with the 3D viewer), so it is
        // written first and the other formats follow unchanged.
        var reportURLs: [URL] = []
        if formats.contains(.inspectionPDF) && InspectionReport.supports(project.kind) {
            let url = outDir.appendingPathComponent(safeName + ExportFormat.inspectionPDF.suffix + ".pdf")
            try? fm.removeItem(at: url)
            progress(String(localized: "Writing \(ExportFormat.inspectionPDF.title)…"))
            try InspectionReport.write(project: project, folder: folder, units: options.displayUnits, to: url,
                                       progress: progress)
            reportURLs.append(url)
        }
        let rest = formats.subtracting([.inspectionPDF])
        if rest.isEmpty { return reportURLs }
        if project.kind == .pipe {
            let urls = try PipeExport.export(project: project, folder: folder, formats: rest, options: options,
                                             outDir: outDir, safeName: safeName, progress: progress)
            return reportURLs + urls
        }
        if project.kind == .tour {
            guard rest.contains(.tourWeb) else { return reportURLs }
            let zip = try TourWebExport.export(name: project.name, folder: folder, outDir: outDir,
                                               safeName: safeName, progress: progress)
            return reportURLs + [zip]
        }

        let plan: PlanModel? = (try? Data(contentsOf: folder.appendingPathComponent(ProjectFile.plan)))
            .flatMap { try? JSONDecoder().decode(PlanModel.self, from: $0) }
        var mesh: MeshData
        if let plan, project.kind == .room {
            mesh = PlanMesher.combined(plan)
        } else {
            mesh = try MeshData(contentsOf: folder.appendingPathComponent(ProjectFile.mesh))
        }
        // Saved measurements (model coordinates, see SavedMeasurement) go into the DXF files and the CSV.
        let measurements = SavedMeasurementFile.load(folder.appendingPathComponent(ProjectFile.measurements))
        // Quantities for the CSV, from the full-detail mesh (before any simplification below).
        var roomQuantities: RoomQuantities?
        var spaceQuantities: SpaceQuantities?
        if rest.contains(.csv) {
            if let plan, project.kind == .room {
                roomQuantities = RoomQuantities.compute(plan)
            } else if project.kind == .space {
                progress(String(localized: "Working out quantities…"))
                spaceQuantities = SpaceQuantities.compute(positions: mesh.positions, indices: mesh.indices)
            }
        }
        if project.kind != .room && options.simplify > 0 {
            progress(String(localized: "Simplifying mesh…"))
            mesh = mesh.simplified(cell: options.simplify)
        }
        if options.colorByClass { mesh = mesh.colouredByClass() }
        let floor: Float = project.kind == .room ? 0 : mesh.floorHeight

        var parts: [(String, MeshData)]
        if let plan, project.kind == .room {
            parts = PlanMesher.parts(plan)
        } else if options.splitByClass && mesh.faceClasses.count == mesh.triangleCount && !mesh.faceClasses.isEmpty {
            parts = mesh.partsByClass().map { ($0.0.name, $0.1) }
        } else {
            parts = [(project.kind == .object ? "Object" : "Scan", mesh)]
        }

        // Photo textures are used for OBJ/GLB/USDZ when the scan has them and full detail is chosen.
        let textured: TexturedMesh? = options.simplify == 0 && !options.colorByClass
            ? try? TexturedMesh(contentsOf: folder.appendingPathComponent(ProjectFile.textured)) : nil

        var section: [(SIMD2<Float>, SIMD2<Float>)] = []
        if project.kind == .space && (rest.contains(.dxfPlan) || rest.contains(.pdfPlan) || rest.contains(.pngPlan)) {
            progress(String(localized: "Cutting plan section…"))
            section = mesh.section(atHeight: options.sectionHeight, floor: floor)
        }

        var urls: [URL] = []
        for format in ExportFormat.allCases where rest.contains(format) {
            let url = outDir.appendingPathComponent(safeName + format.suffix + "." + format.fileExtension)
            try? fm.removeItem(at: url)
            progress(String(localized: "Writing \(format.title)…"))
            switch format {
            case .dxfPlan:
                if let plan, project.kind == .room {
                    try DXFExport.floorPlan(plan, to: url, unit: options.unit, units: options.displayUnits,
                                            measurements: measurements)
                } else {
                    try DXFExport.section(section, to: url, unit: options.unit, measurements: measurements,
                                          floor: floor, units: options.displayUnits)
                }
            case .dxf3D:
                try DXFExport.mesh(parts: parts, to: url, unit: options.unit, floor: floor, measurements: measurements,
                                   units: options.displayUnits)
            case .ifc:
                if let plan, project.kind == .room {
                    try IFCExport.room(plan, name: project.name, to: url)
                } else {
                    try IFCExport.mesh(parts: parts, name: project.name, floor: floor, to: url)
                }
            case .pdfPlan, .pngPlan:
                let drawing = PlanDrawing(plan: project.kind == .room ? plan : nil, section: section, title: project.name, units: options.displayUnits)
                if format == .pdfPlan { try PlanImageExport.pdf(drawing, to: url) } else { try PlanImageExport.png(drawing, to: url) }
            case .obj:
                if let textured, !textured.pages.isEmpty {
                    progress(String(localized: "Writing textured OBJ…"))
                    let dir = outDir.appendingPathComponent(safeName + "-obj", isDirectory: true)
                    try? fm.removeItem(at: dir)
                    try MeshFormats.texturedOBJ(textured, textures: folder, name: safeName, in: dir)
                    let zip = outDir.appendingPathComponent(safeName + "-obj.zip")
                    try? fm.removeItem(at: zip)
                    try zipFolder(dir, to: zip)
                    try? fm.removeItem(at: dir)
                    urls.append(zip)
                    continue
                }
                try MeshFormats.obj(parts: parts, to: url)
            case .usdz:
                let model = folder.appendingPathComponent(ProjectFile.model)
                if project.kind == .object && fm.fileExists(atPath: model.path) {
                    try fm.copyItem(at: model, to: url)
                } else if let textured, !textured.pages.isEmpty {
                    try SceneExport.write(SceneExport.texturedScene(textured, folder: folder, dollhouse: false), to: url)
                } else {
                    try SceneExport.usdz(parts: parts, to: url)
                }
            case .roomPlanUSDZ:
                try fm.copyItem(at: folder.appendingPathComponent(ProjectFile.roomUSDZ), to: url)
            case .glb:
                if let textured, !textured.pages.isEmpty {
                    try MeshFormats.texturedGLB(textured, textures: folder, to: url)
                } else {
                    try MeshFormats.glb(parts: parts, to: url)
                }
            case .stl:
                try MeshFormats.stl(mesh, floor: floor, to: url)
            case .ply:
                try MeshFormats.ply(mesh, floor: floor, to: url)
            case .pts:
                try MeshFormats.pts(mesh, floor: floor, to: url)
            case .xyz:
                try MeshFormats.xyz(mesh, floor: floor, to: url)
            case .e57:
                // Metres regardless of options.unit (E57 is defined in metres), like PTS/PLY.
                try MeshFormats.e57(mesh, floor: floor, name: project.name, to: url)
            case .pipeReport, .pipeDXF, .pipeIFC, .pipeCSV, .pipePNG, .tourWeb, .inspectionPDF:
                continue
            case .csv:
                var text = ""
                if project.kind == .room {
                    guard let plan else { continue }
                    text = csv(plan, units: options.displayUnits)
                }
                text += quantitiesCSV(room: roomQuantities, space: spaceQuantities, units: options.displayUnits)
                text += measurementsCSV(measurements, floor: floor, units: options.displayUnits)
                if text.isEmpty { text = csvRow(["No saved measurements"]) + "\n" }
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            urls.append(url)
        }
        return reportURLs + urls
    }

    /// Zips a folder with the system's built-in archiver (the same one Files uses).
    static func zipFolder(_ dir: URL, to zip: URL) throws {
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &coordError) { tmp in
            do { try FileManager.default.copyItem(at: tmp, to: zip) } catch { copyError = error }
        }
        if let e = coordError ?? (copyError as NSError?) { throw e }
    }

    static func csv(_ plan: PlanModel, units: UnitSystem) -> String {
        var rows = ["Type,Label,Width (m),Depth (m),Height (m),Width,Height,Centre X (m),Centre Y (m)"]
        for e in plan.elements {
            let kind = e.kind.rawValue.capitalized
            rows.append([kind, e.label, num(e.size.x, 1000), num(e.size.y, 1000), num(e.size.z, 1000),
                         units.length(e.size.x), units.length(e.size.z), num(e.center.x, 1000), num(e.center.y, 1000)]
                .map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: ","))
        }
        rows.append("")
        rows.append("\"Floor area\",\"\(units.area(plan.floorArea))\",\(num(plan.floorArea, 100))")
        rows.append("\"Total wall length\",\"\(units.length(plan.wallLength))\",\(num(plan.wallLength, 100))")
        rows.append("\"Ceiling height\",\"\(units.length(plan.ceilingHeight))\",\(num(plan.ceilingHeight, 100))")
        return rows.joined(separator: "\n") + "\n"
    }

    /// One CSV row with every field quoted.
    static func csvRow(_ fields: [String]) -> String {
        fields.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
    }

    /// The "Quantities" section (plan D2), appended after the existing rows so older readers still parse the file.
    /// Columns: name, value in the user's units, value in metres, the metric unit, note. Empty when there is nothing.
    static func quantitiesCSV(room: RoomQuantities?, space: SpaceQuantities?, units: UnitSystem) -> String {
        var rows: [String] = []
        func add(_ name: String, _ value: Float?, _ kind: String, note: String = "") {
            guard let value else {
                rows.append(csvRow([name, "not available", "", "", note]))
                return
            }
            let shown: String
            let unit: String
            switch kind {
            case "area": shown = units.area(value); unit = "m2"
            case "volume": shown = units.volume(value); unit = "m3"
            default: shown = units.length(value); unit = "m"
            }
            rows.append(csvRow([name, shown, num(value, 1000), unit, note]))
        }
        if let q = room {
            rows.append(csvRow(["Quantities"]))
            rows.append(csvRow(["Quantity", "Value", "Value (metric)", "Unit", "Note"]))
            add("Floor area", q.floorArea, "area", note: q.floorNote ?? "")
            add("Wall area (net)", q.wallNetArea, "area", note: "One face of every wall, less doors, windows and openings")
            add("Wall area (gross)", q.wallGrossArea, "area")
            add("Openings in walls", q.wallOpeningArea, "area")
            add("Ceiling height", q.ceilingHeight, "length")
            add("Volume", q.volume, "volume", note: "Floor area x ceiling height")
            rows.append("")
            rows.append(csvRow(["Wall", "Label", "Length (m)", "Height (m)", "Gross area (m2)", "Openings (m2)",
                                "Net area (m2)", "Openings", "Net area"]))
            for (i, w) in q.walls.enumerated() {
                rows.append(csvRow(["Wall \(i + 1)", w.label, num(w.length, 1000), num(w.height, 1000), num(w.grossArea, 1000),
                                    num(w.openingArea, 1000), num(w.netArea, 1000), "\(w.openingCount)", units.area(w.netArea)]))
            }
        } else if let q = space {
            rows.append(csvRow(["Quantities (approximate, from the scan's surface)"]))
            rows.append(csvRow(["Quantity", "Value", "Value (metric)", "Unit", "Note"]))
            add("Floor area, approximate", q.floorArea, "area",
                note: "Near-level faces within 15 cm of the floor height; floor hidden under furniture is not included")
            add("Ceiling height, approximate", q.ceilingHeight, "length")
            if q.volume != nil {
                add("Volume, approximate", q.volume, "volume", note: "Enclosed by the scanned surface")
            } else {
                add("Volume, approximate", nil, "volume", note: "not available: " + (q.volumeNote ?? SpaceQuantities.openingsNote))
            }
            add("Volume estimate, approximate", q.volumeEstimate, "volume", note: "Estimate: floor area x ceiling height")
        }
        guard !rows.isEmpty else { return "" }
        return "\n" + rows.joined(separator: "\n") + "\n"
    }

    /// The "Saved measurements" section (plan D3). Points use the DXF's axes and floor: X right, Y forward, Z up
    /// from `floor` (MeshData.toCAD). Empty when nothing is saved.
    static func measurementsCSV(_ list: [SavedMeasurement], floor: Float, units: UnitSystem) -> String {
        guard !list.isEmpty else { return "" }
        var rows: [String] = []
        rows.append(csvRow(["Saved measurements"]))
        rows.append(csvRow(["Name", "Kind", "Length", "Length (m)", "A X (m)", "A Y (m)", "A Z (m)",
                            "B X (m)", "B Y (m)", "B Z (m)"]))
        for (i, m) in list.enumerated() {
            let a = MeshData.toCAD(m.a, floor: floor)
            let b = MeshData.toCAD(m.b, floor: floor)
            let kind = m.kind == .height ? "Height" : "Distance"
            rows.append(csvRow([m.title(number: i + 1), kind, units.length(m.length), num(m.length, 1000),
                                num(a.x, 1000), num(a.y, 1000), num(a.z, 1000), num(b.x, 1000), num(b.y, 1000), num(b.z, 1000)]))
        }
        return "\n" + rows.joined(separator: "\n") + "\n"
    }
}
