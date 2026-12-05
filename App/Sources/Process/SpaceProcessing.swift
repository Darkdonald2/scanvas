import Foundation
import SceneKit
import simd

/// Turns a finished LiDAR scan into the saved project files: smoothing, vertex colour, photo textures.
/// Shared by Space scans and Pipe surveys.
///
/// Plan E2: the work is split into steps (see ProcessingState.swift). Space scans save what processing needs at
/// Finish and record each finished step in processing.json, so processing can stop at a step boundary and be
/// continued later from the last finished step. Pipes run the same steps in memory, without saving anything for
/// resuming. With the app kept in front, a Space scan runs exactly the same code on the same data as before E2:
/// the saved copies are only read when a run is continued.
enum SpaceProcessing {
    /// Everything processing needs from the scanner. Once taken, the live scanner is no longer needed.
    struct Inputs {
        var collected: MeshData
        /// Every keyframe, drift-corrected (photo keyframes are those with `photo >= 0`).
        var frames: [Keyframe]
        var notes: ProcessingNotes
    }

    /// Settings › Processing › "Resume after leaving the app" (plan E2). Off: Space scans are processed in memory
    /// only, as before (the short background grace and the notification still apply).
    static var resumableEnabled: Bool { UserDefaults.standard.object(forKey: "resumableProcessing") as? Bool ?? true }

    /// Today's processing settings, for a scan being finished now.
    static func settings(smooth: Bool, colour: Bool, fillHoles: Bool, photoFrames: Int) -> ProcessingSettings {
        let defaults = UserDefaults.standard
        let clean = defaults.object(forKey: "cleanMesh") as? Bool ?? false
        let refine = defaults.object(forKey: "refineCameras") as? Bool ?? true
        return ProcessingSettings(clean: clean, refine: refine, smooth: smooth, colour: colour, fillHoles: fillHoles,
                                  compact: Texturer.compactCharts, fullRes: Keyframe.fullResolution, photoFrames: photoFrames)
    }

    /// Takes the keyframes (after waiting for photo writes) and the scanner's report lines, then clears the
    /// scanner's copy of the keyframes so only one copy is in memory. Call after `scanner.stop()`.
    static func inputs(_ collected: MeshData, scanner: MeshScanner) -> Inputs {
        let frames = scanner.finishedKeyframes()
        var warnings: String?
        if scanner.captureWarnings {
            warnings = "capture warnings: \(scanner.photosSkippedTooFast) photos skipped while moving too fast"
        }
        let notes = ProcessingNotes(coverage: scanner.coverageSummary, overlay: scanner.coverageOverlaySummary,
                                    startHold: scanner.startHoldSummary, warnings: warnings)
        scanner.clearKeyframes()
        return Inputs(collected: collected, frames: frames, notes: notes)
    }

    /// Writes mesh.bin (and textured.bin + textures when photos were captured) into `folder`.
    /// Returns the final mesh and a scene suitable for the thumbnail. `fillHoles` (plan A5, Space scans only;
    /// Pipes leave it off) fills small flat holes after colouring and before the mesh is saved and textured.
    /// Used by Pipes: everything stays in memory, nothing is saved for resuming.
    static func process(_ collected: MeshData, scanner: MeshScanner, folder: URL, smooth: Bool, colour: Bool,
                        fillHoles: Bool = false,
                        report: @escaping (String, Double) -> Void) throws -> (MeshData, SCNScene) {
        // Held in an optional and cleared once handed over, so the run holds the only copy (the texturer frees the
        // keyframe images as it goes; before E2 the scanner's copy was cleared for the same reason).
        var inputs: Inputs? = Self.inputs(collected, scanner: scanner)
        let photoFrames = inputs?.frames.filter { $0.photo >= 0 }.count ?? 0
        let s = settings(smooth: smooth, colour: colour, fillHoles: fillHoles, photoFrames: photoFrames)
        let notes = inputs?.notes ?? ProcessingNotes(coverage: "", overlay: nil, startHold: "", warnings: nil)
        let state = ProcessingState(stage: .inputsSaved, settings: s, notes: notes)
        let run = SpaceRun(folder: folder, state: state, persist: false, control: nil, report: report)
        if let given = inputs { run.give(given) }
        inputs = nil
        return try run.run(from: .mesh)
    }

    // MARK: Saving the inputs (plan E2)

    /// Bytes the saved inputs will take, roughly.
    static func inputBytes(_ inputs: Inputs) -> Int64 {
        let pixels = Int64(Keyframe.width * Keyframe.height)
        let perFrame: Int64 = pixels * 5 + 128
        let frames = Int64(inputs.frames.count) * perFrame
        let vertices = Int64(inputs.collected.vertexCount) * 24
        let faces = Int64(inputs.collected.triangleCount) * 13
        return frames + vertices + faces
    }

    /// Writes Processing/collected.bin, Processing/keyframes.bin and processing.json (stage "inputs saved").
    /// Throws when there is not enough free space or a write fails; nothing is left behind then, and the caller
    /// processes in memory as before E2.
    static func saveInputs(_ inputs: Inputs, settings: ProcessingSettings, folder: URL) throws -> ProcessingState {
        let fm = FileManager.default
        let work = ProcessingStateFile.workFolder(in: folder)
        // Keep a margin for the textures and the photos still to be written.
        let needed = inputBytes(inputs) + 500_000_000
        let values = try? folder.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage, free < needed {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            try inputs.collected.write(to: work.appendingPathComponent(ProcessingFile.collected))
            try writeKeyframes(inputs.frames, to: work.appendingPathComponent(ProcessingFile.keyframes))
            let state = ProcessingState(stage: .inputsSaved, settings: settings, notes: inputs.notes)
            try ProcessingStateFile.save(state, in: folder)
            return state
        } catch {
            try? fm.removeItem(at: ProcessingStateFile.url(in: folder))
            try? fm.removeItem(at: work)
            throw error
        }
    }

    static func writeKeyframes(_ frames: [Keyframe], to url: URL) throws {
        let writer = try KeyframeFile.Writer(url: url, width: Keyframe.width, height: Keyframe.height, count: frames.count)
        do {
            for f in frames { try writer.append(f.record) }
            try writer.finish()
        } catch {
            writer.cancel()
            throw error
        }
    }

    /// Reads saved keyframes; with `photosOnly`, the others are skipped without being loaded.
    static func readKeyframes(_ url: URL, photosOnly: Bool) throws -> [Keyframe] {
        var out: [Keyframe] = []
        let header = try KeyframeFile.read(url, include: { photo in !photosOnly || photo >= 0 }) { r in
            out.append(Keyframe(record: r))
        }
        guard header.width == Keyframe.width, header.height == Keyframe.height else { throw CocoaError(.fileReadCorruptFile) }
        return out
    }

    // MARK: Finishing a Space scan (plan E2)

    /// After a Space run: the thumbnail, the summary in project.json (re-read, so a rename or notes made meanwhile
    /// are kept), then the processing files and, last, processing.json. Returns the saved project, or nil when the
    /// scan was deleted meanwhile. Any thread.
    static func complete(projectID: UUID, fallback: ScanProject?, mesh: MeshData, scene: SCNScene,
                         folder: URL) throws -> ScanProject? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return nil }
        if let thumb = SceneExport.thumbnail(of: scene) {
            try? thumb.write(to: folder.appendingPathComponent(ProjectFile.thumbnail))
        }
        guard var project = ProjectStore.readInfo(projectID) ?? fallback else { return nil }
        let b = mesh.bounds
        let size = b.max - b.min
        let units = UnitSystem.current
        project.summary = "\(mesh.triangleCount.formatted()) triangles · \(units.length(size.x)) × \(units.length(size.z))"
        try ProjectStore.writeInfo(project)
        try? fm.removeItem(at: ProcessingStateFile.workFolder(in: folder))
        try? fm.removeItem(at: ProcessingStateFile.url(in: folder))
        return project
    }

    // MARK: Conversions

    static func floats(_ m: simd_float4x4) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(16)
        for c in 0..<4 {
            let col: SIMD4<Float> = m[c]
            out.append(col.x)
            out.append(col.y)
            out.append(col.z)
            out.append(col.w)
        }
        return out
    }

    static func matrix(_ a: [Float]) -> simd_float4x4 {
        guard a.count == 16 else { return matrix_identity_float4x4 }
        let c0 = SIMD4<Float>(a[0], a[1], a[2], a[3])
        let c1 = SIMD4<Float>(a[4], a[5], a[6], a[7])
        let c2 = SIMD4<Float>(a[8], a[9], a[10], a[11])
        let c3 = SIMD4<Float>(a[12], a[13], a[14], a[15])
        return simd_float4x4(c0, c1, c2, c3)
    }

    static func vector(_ a: [Float]) -> SIMD3<Float> {
        guard a.count == 3 else { return .zero }
        return SIMD3<Float>(a[0], a[1], a[2])
    }
}

extension Keyframe {
    /// Plain values for the keyframe file (plan E2). Exact: floats and half-precision bit patterns are copied as they are.
    var record: KeyframeRecord {
        let position: [Float] = [cameraPosition.x, cameraPosition.y, cameraPosition.z]
        let bits: [UInt16] = depth.map { $0.bitPattern }
        return KeyframeRecord(photo: Int32(photo), sharpness: sharpness, fx: fx, fy: fy, cx: cx, cy: cy,
                              worldToCamera: SpaceProcessing.floats(worldToCamera), cameraPosition: position,
                              rgb: rgb, depth: bits)
    }

    init(record r: KeyframeRecord) {
        let depth: [Float16] = r.depth.map { Float16(bitPattern: $0) }
        self.init(rgb: r.rgb, depth: depth, worldToCamera: SpaceProcessing.matrix(r.worldToCamera),
                  cameraPosition: SpaceProcessing.vector(r.cameraPosition),
                  fx: r.fx, fy: r.fy, cx: r.cx, cy: r.cy, photo: Int(r.photo), sharpness: r.sharpness)
    }
}

/// Asks a running processing job to stop at the next step boundary. Any thread.
final class ProcessingControl {
    private let lock = NSLock()
    private var stop = false

    var stopRequested: Bool {
        lock.lock(); defer { lock.unlock() }
        return stop
    }

    func requestStop() {
        lock.lock(); stop = true; lock.unlock()
    }

    /// The app is in front again (or a background task gave more time): carry on instead of stopping.
    func cancelStop() {
        lock.lock(); stop = false; lock.unlock()
    }
}

/// Thrown when a run stopped at a step boundary because it was asked to. The folder is consistent and the state
/// file says where to continue.
struct ProcessingStopped: Error {}

/// One run of the Space processing steps, from a given step to the end. Runs on one background thread.
final class SpaceRun {
    let folder: URL
    /// Save each finished step (Space scans with resumable processing). False: in memory only (Pipes).
    let persist: Bool
    let control: ProcessingControl?
    private(set) var state: ProcessingState
    private let progress: (String, Double) -> Void
    /// The mesh as collected; dropped once the mesh step has used it.
    private var collected: MeshData?
    /// Before the mesh step: every keyframe. After it: the photo keyframes (refined after the refine step).
    private var frames: [Keyframe]?
    /// The processed mesh (what mesh.bin holds).
    private var mesh: MeshData?

    init(folder: URL, state: ProcessingState, persist: Bool, control: ProcessingControl?,
         report: @escaping (String, Double) -> Void) {
        self.folder = folder
        self.state = state
        self.persist = persist
        self.control = control
        self.progress = report
    }

    /// Hands over the inputs already in memory (a scan just finished), so they are not read back from disk.
    func give(_ inputs: SpaceProcessing.Inputs) {
        collected = inputs.collected
        frames = inputs.frames
    }

    private var work: URL { ProcessingStateFile.workFolder(in: folder) }
    private var photos: URL { folder.appendingPathComponent(ProjectFile.keyframes, isDirectory: true) }

    /// Remember the step and memory use on disk, so if the app is closed mid-way the next launch can say where.
    private func report(_ text: String, _ value: Double) {
        ProcessingMonitor.stage(text)
        progress(text, value)
    }

    /// Runs `first` and every later step. Throws `ProcessingStopped` at a step boundary when asked to stop.
    func run(from first: ProcessingStep) throws -> (MeshData, SCNScene) {
        ProcessingMonitor.begin()
        defer { ProcessingMonitor.end() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if persist {
            state.attempts += 1
            state.updated = Date()
            try ProcessingStateFile.save(state, in: folder)
        }
        var step = first
        while step != .finish {
            let lines: [String]
            switch step {
            case .mesh: lines = try meshStep()
            case .refine: lines = try refineStep()
            case .texture: lines = try textureStep()
            case .finish: lines = []
            }
            if let stage = step.reaches {
                state.reached(stage, lines: lines)
                if persist { try ProcessingStateFile.save(state, in: folder) }
            }
            guard let next = step.next(state.settings) else { break }
            // Only a run that saves its steps may stop: one held in memory could not be continued later.
            if persist && control?.stopRequested == true { throw ProcessingStopped() }
            step = next
        }
        return try finishStep()
    }

    // MARK: Steps

    private func meshStep() throws -> [String] {
        let s = state.settings
        if collected == nil || frames == nil { try loadInputs() }
        guard var mesh = collected, let all = frames else { throw CocoaError(.fileReadCorruptFile) }
        collected = nil
        var log = ["collected: \(mesh.triangleCount) triangles, \(mesh.vertexCount) vertices, classes \(mesh.faceClasses.count)"]
        if s.clean {
            report(String(localized: "Cleaning mesh…"), 0.01)
            let cleaned = mesh.cleaned()
            if !cleaned.isEmpty { mesh = cleaned }
            log.append("cleaned: \(mesh.triangleCount) triangles")
        }
        if s.smooth {
            report(String(localized: "Smoothing mesh…"), 0.015)
            mesh = mesh.smoothed()
            log.append("smoothed: \(mesh.triangleCount) triangles, normals match winding \(SceneExport.facesTowardNormals(mesh))")
        }
        // Face every surface towards where the scanner was (keeps the scan from turning inside out).
        let cameras = all.map { $0.cameraPosition }
        if !cameras.isEmpty {
            mesh = mesh.orientedToward(cameras: cameras)
            log.append("oriented to \(cameras.count) camera positions, normals match winding \(SceneExport.facesTowardNormals(mesh))")
        }
        report(String(localized: "Facing surfaces…"), 0.018)
        log.append(state.notes.coverage)
        if let overlay = state.notes.overlay { log.append(overlay) }
        if s.colour {
            report(String(localized: "Colouring mesh…"), 0.02)
            MeshScanner.colourize(&mesh, frames: all) { p in self.report(String(localized: "Colouring mesh…"), 0.02 + 0.08 * p) }
        }
        if s.fillHoles {
            // After colouring, so a new centre vertex takes the average colour of its rim (colourize would leave a
            // vertex over a real opening grey). The filled triangles are ordinary triangles from here on: the
            // texturer gives them a photo only if one really sees a surface there, otherwise they go with the
            // other unseen triangles into the vertex-coloured part.
            report(String(localized: "Filling small holes…"), 0.1)
            let filled = mesh.fillSmallHoles()
            log.append(filled.summary)
        }
        try mesh.write(to: folder.appendingPathComponent(ProjectFile.mesh))
        self.mesh = mesh
        // Only the photo keyframes are needed from here on (none without colour).
        frames = s.textures ? all.filter { $0.photo >= 0 } : nil
        return log
    }

    /// The processing.txt lines that come before camera refinement (or texturing when refinement is off).
    private func photoLines(_ count: Int) -> [String] {
        var log = ["photo keyframes: \(count), memory \(ProcessingMonitor.footprintMB()) MB", state.notes.startHold]
        if let warnings = state.notes.warnings { log.append(warnings) }
        return log
    }

    private func refineStep() throws -> [String] {
        let list = try takePhotoFrames(refined: false)
        let mesh = try currentMesh()
        var log = photoLines(list.count)
        report(String(localized: "Refining cameras…"), 0.1)
        let outcome = CameraRefiner.refine(list, mesh: mesh) { p in
            self.report(String(localized: "Refining cameras…"), 0.1 + 0.1 * p)
        }
        // Photos that fit the mesh nowhere are left out: they would paint things in the wrong place.
        frames = zip(outcome.frames, outcome.keep).filter { $0.1 }.map { $0.0 }
        log.append(outcome.summary)
        if persist {
            var records: [CameraRecord] = []
            records.reserveCapacity(outcome.frames.count)
            for (f, keep) in zip(outcome.frames, outcome.keep) {
                let position: [Float] = [f.cameraPosition.x, f.cameraPosition.y, f.cameraPosition.z]
                records.append(CameraRecord(keep: keep, worldToCamera: SpaceProcessing.floats(f.worldToCamera),
                                            cameraPosition: position))
            }
            try CameraFile.write(records, to: work.appendingPathComponent(ProcessingFile.cameras))
        }
        return log
    }

    private func textureStep() throws -> [String] {
        let s = state.settings
        // Taken out of `frames` so the texturer holds the only copy and can free the images as it goes.
        var list = try takePhotoFrames(refined: s.refines)
        let mesh = try currentMesh()
        var log: [String] = s.refines ? [] : photoLines(list.count)
        let textured = try Texturer.build(mesh: mesh, keyframes: &list, photos: photos, output: folder,
                                          fullResolution: s.fullRes, compact: s.compact) { p in
            self.report(p.message, 0.2 + 0.76 * p.fraction)
        }
        log.append("texturing: " + Texturer.lastStats + ", memory \(ProcessingMonitor.footprintMB()) MB")
        let url = folder.appendingPathComponent(ProjectFile.textured)
        if !textured.pages.isEmpty {
            try textured.write(to: url)
        } else if persist {
            // A run cut off after writing textures that this run does not make: leave nothing stale behind.
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("rest"))
        }
        return log
    }

    private func finishStep() throws -> (MeshData, SCNScene) {
        let mesh = try currentMesh()
        frames = nil
        try? FileManager.default.removeItem(at: photos)
        report(String(localized: "Saving…"), 0.97)
        let s = state.settings
        let settings = "settings: clean \(s.clean), refine \(s.refine), smooth \(s.smooth), fill holes \(s.fillHoles), compact \(s.compact), full-res \(s.fullRes)"
        try? ([settings] + state.log).joined(separator: "\n").write(to: folder.appendingPathComponent("processing.txt"), atomically: true, encoding: .utf8)
        // The thumbnail uses the coloured mesh: loading every full-size texture page just for a small picture
        // used close to a gigabyte on long scans.
        let preview = mesh.triangleCount > 300_000 ? mesh.simplified(cell: 0.05) : mesh
        return (mesh, SceneExport.scene(parts: [("Scan", preview)]))
    }

    // MARK: Loading saved data (only when a run is continued)

    private func loadInputs() throws {
        report(String(localized: "Loading the saved scan…"), 0.005)
        collected = try MeshData(contentsOf: work.appendingPathComponent(ProcessingFile.collected))
        frames = try SpaceProcessing.readKeyframes(work.appendingPathComponent(ProcessingFile.keyframes), photosOnly: false)
    }

    private func currentMesh() throws -> MeshData {
        if let mesh { return mesh }
        let loaded = try MeshData(contentsOf: folder.appendingPathComponent(ProjectFile.mesh))
        mesh = loaded
        return loaded
    }

    /// The photo keyframes, handed over (the property is cleared). Read from disk when continuing a run; with
    /// `refined`, the saved camera refinement is applied and the photos it left out are dropped.
    private func takePhotoFrames(refined: Bool) throws -> [Keyframe] {
        if let list = frames {
            frames = nil
            return list
        }
        report(String(localized: "Loading the saved photos…"), 0.1)
        var list = try SpaceProcessing.readKeyframes(work.appendingPathComponent(ProcessingFile.keyframes), photosOnly: true)
        guard refined else { return list }
        let cameras = try CameraFile.read(work.appendingPathComponent(ProcessingFile.cameras))
        guard cameras.count == list.count else { throw CocoaError(.fileReadCorruptFile) }
        var kept: [Keyframe] = []
        kept.reserveCapacity(list.count)
        for i in list.indices where cameras[i].keep {
            var f = list[i]
            f.worldToCamera = SpaceProcessing.matrix(cameras[i].worldToCamera)
            f.cameraPosition = SpaceProcessing.vector(cameras[i].cameraPosition)
            kept.append(f)
        }
        list = []
        return kept
    }
}

/// Notes the current processing step and the app's memory use, so a scan that closes the app can be traced.
enum ProcessingMonitor {
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    // A small file rather than UserDefaults: it is on disk at once, even if the system closes the app a moment later.
    private static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("processing-stage.txt")
    }
    private static var last = ""
    private static let lock = NSLock()

    static func begin() { last = ""; stage("Started") }
    static func stage(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        guard text != last else { return }
        last = text
        try? "\(text) (\(footprintMB()) MB in use)".write(to: url, atomically: true, encoding: .utf8)
    }
    static func end() { try? FileManager.default.removeItem(at: url) }

    /// Set when the last processing never finished: the step it reached.
    static var unfinished: String? { try? String(contentsOf: url, encoding: .utf8) }
    static func dismiss() { end() }
}
