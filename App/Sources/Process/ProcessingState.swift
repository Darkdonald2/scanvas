import Foundation

// Plan E2: resumable Space processing. Everything in this file is plain Foundation (no simd, no ARKit, no UIKit),
// so the state file, the stage decision and the two binary formats are checked by Tests/ProcessingState/main.swift.
//
// A Space scan is processed in four steps. Each finished step is a "stage" recorded in processing.json, and its
// output is in the project folder, so a later run (the Continue button, the app coming back to the foreground, or
// a background processing task) starts from the last finished stage instead of from scratch:
//
//   step      needs                                              produces                         stage reached
//   mesh      Processing/collected.bin, Processing/keyframes.bin mesh.bin (cleaned, smoothed,     meshSaved
//                                                                oriented, coloured, holes filled)
//   refine    mesh.bin, keyframes.bin (photo keyframes)          Processing/cameras.bin           camerasRefined
//   texture   mesh.bin, keyframes.bin, cameras.bin (if refine),  tex_N.jpg, textured.bin          textured
//             Keyframes/photo_N.jpg (if any photos)
//   finish    mesh.bin                                           processing.txt, thumb.jpg,       (state file
//                                                                project.json summary; deletes    deleted)
//                                                                Keyframes/ and Processing/
//
// Every file is written to a temporary name and moved into place, and the state is written after the step's
// output, so a crash or kill mid-step leaves the previous stage's files and state: the step simply runs again.

/// File names used by resumable processing (next to `ProjectFile`'s).
enum ProcessingFile {
    /// The state file, at the top of the project folder. Its presence means "processing not finished".
    static let state = "processing.json"
    /// Folder for the inputs and intermediate results; deleted when processing finishes.
    static let folder = "Processing"
    /// The mesh as collected from ARKit at Finish (MeshData format).
    static let collected = "collected.bin"
    /// Every keyframe, drift-corrected, written once at Finish (`KeyframeFile` format).
    static let keyframes = "keyframes.bin"
    /// The refined camera poses and which photos to keep (`CameraFile` format).
    static let cameras = "cameras.bin"
}

/// The processing settings in force when the scan was finished. A resumed run uses these, not today's Settings.
struct ProcessingSettings: Codable, Equatable {
    var clean: Bool
    var refine: Bool
    var smooth: Bool
    var colour: Bool
    var fillHoles: Bool
    var compact: Bool
    var fullRes: Bool
    /// Keyframes with a saved photo when the scan finished (0: no photos on disk to texture from).
    var photoFrames: Int

    /// Camera refinement runs (only with colour, as before E2).
    var refines: Bool { colour && refine }
    /// Texturing runs (with colour; with no photos it produces nothing, as before E2).
    var textures: Bool { colour }
}

/// Lines from the scanner for processing.txt, taken at Finish because the scanner is gone when a run resumes.
struct ProcessingNotes: Codable, Equatable {
    var coverage: String
    var overlay: String?
    var startHold: String
    var warnings: String?
}

/// A finished step, as recorded in processing.json.
enum ProcessingStage: String, Codable, CaseIterable {
    case inputsSaved = "inputs-saved"
    case meshSaved = "mesh-saved"
    case camerasRefined = "cameras-refined"
    case textured = "textured"

    /// The step after this stage (before skipping steps the settings leave out).
    var nextStep: ProcessingStep {
        switch self {
        case .inputsSaved: return .mesh
        case .meshSaved: return .refine
        case .camerasRefined: return .texture
        case .textured: return .finish
        }
    }
}

/// One step of Space processing.
enum ProcessingStep: Int, Comparable, CaseIterable {
    case mesh = 0, refine, texture, finish

    static func < (a: ProcessingStep, b: ProcessingStep) -> Bool { a.rawValue < b.rawValue }

    /// The stage reached when this step has finished (nil for finish: the state file is deleted then).
    var reaches: ProcessingStage? {
        switch self {
        case .mesh: return .meshSaved
        case .refine: return .camerasRefined
        case .texture: return .textured
        case .finish: return nil
        }
    }

    func applies(_ s: ProcessingSettings) -> Bool {
        switch self {
        case .mesh, .finish: return true
        case .refine: return s.refines
        case .texture: return s.textures
        }
    }

    /// This step, or the first one after it that the settings use.
    func firstApplicable(_ s: ProcessingSettings) -> ProcessingStep {
        var step = self
        while !step.applies(s), let next = ProcessingStep(rawValue: step.rawValue + 1) { step = next }
        return step
    }

    /// The next step the settings use (nil after finish).
    func next(_ s: ProcessingSettings) -> ProcessingStep? {
        guard let after = ProcessingStep(rawValue: rawValue + 1) else { return nil }
        return after.firstApplicable(s)
    }

    /// The step before this one that the settings use (nil before mesh).
    func previous(_ s: ProcessingSettings) -> ProcessingStep? {
        var r = rawValue - 1
        while r >= 0 {
            if let step = ProcessingStep(rawValue: r), step.applies(s) { return step }
            r -= 1
        }
        return nil
    }
}

/// processing.json.
struct ProcessingState: Codable, Equatable {
    static let currentVersion = 1
    /// After this many runs start at the same stage without getting further (the app keeps being closed there,
    /// for example by running out of memory), processing no longer continues by itself; the button still works.
    static let autoResumeLimit = 3

    var version = ProcessingState.currentVersion
    /// A `ProcessingStage` raw value. Kept as text so an unknown value is reported, not a decoding failure.
    var stage: String
    var settings: ProcessingSettings
    var notes: ProcessingNotes
    /// processing.txt lines so far (each finished step adds its own).
    var log: [String] = []
    /// Runs started since the stage was last reached.
    var attempts = 0
    var started = Date()
    var updated = Date()

    init(stage: ProcessingStage, settings: ProcessingSettings, notes: ProcessingNotes, log: [String] = []) {
        self.stage = stage.rawValue
        self.settings = settings
        self.notes = notes
        self.log = log
    }

    var mayAutoResume: Bool { attempts < Self.autoResumeLimit }

    /// Records a finished step: the new stage and its lines; the attempt count starts again.
    mutating func reached(_ stage: ProcessingStage, lines: [String], at date: Date = Date()) {
        self.stage = stage.rawValue
        log += lines
        attempts = 0
        updated = date
    }
}

/// Which files are in the project folder.
struct ProcessingDisk: Equatable {
    var collected = false
    var keyframes = false
    var mesh = false
    var cameras = false
    var photos = false

    init(collected: Bool = false, keyframes: Bool = false, mesh: Bool = false, cameras: Bool = false, photos: Bool = false) {
        self.collected = collected
        self.keyframes = keyframes
        self.mesh = mesh
        self.cameras = cameras
        self.photos = photos
    }

    /// Looks in a project folder. `meshName` and `photosName` are ProjectFile.mesh and ProjectFile.keyframes.
    init(folder: URL, meshName: String = "mesh.bin", photosName: String = "Keyframes") {
        let fm = FileManager.default
        let work = folder.appendingPathComponent(ProcessingFile.folder, isDirectory: true)
        collected = fm.fileExists(atPath: work.appendingPathComponent(ProcessingFile.collected).path)
        keyframes = fm.fileExists(atPath: work.appendingPathComponent(ProcessingFile.keyframes).path)
        cameras = fm.fileExists(atPath: work.appendingPathComponent(ProcessingFile.cameras).path)
        mesh = fm.fileExists(atPath: folder.appendingPathComponent(meshName).path)
        var isDir: ObjCBool = false
        photos = fm.fileExists(atPath: folder.appendingPathComponent(photosName).path, isDirectory: &isDir) && isDir.boolValue
    }
}

/// What to do with a project folder.
enum ProcessingPlan: Equatable {
    /// No state file: an old scan, a finished scan, or not a Space scan. Nothing to show.
    case nothing
    /// Continue with this step.
    case run(ProcessingStep)
    /// There is unfinished processing but it cannot be continued (the reason is for the user).
    case cannotResume(String)

    var canRun: Bool {
        if case .run = self { return true }
        return false
    }
}

enum ProcessingResume {
    static let versionMessage = NSLocalizedString("This scan was left unfinished by a different version of Scanvas, so its processing cannot be continued.", comment: "")
    static let damagedMessage = NSLocalizedString("The processing record for this scan is damaged, so its processing cannot be continued.", comment: "")
    static let stageMessage = NSLocalizedString("The processing record for this scan names a step this version of Scanvas does not know, so it cannot be continued.", comment: "")
    static let inputsMessage = NSLocalizedString("The scan data saved for processing is missing, so its processing cannot be continued.", comment: "")
    static let photosMessage = NSLocalizedString("The photos taken during this scan are missing, so its processing cannot be continued.", comment: "")

    /// Reads processing.json. Unknown or mismatched versions and damaged files give a message, never a crash.
    static func decode(_ data: Data) -> (state: ProcessingState?, message: String?) {
        struct VersionOnly: Decodable { var version: Int? }
        guard let head = try? JSONDecoder().decode(VersionOnly.self, from: data) else { return (nil, damagedMessage) }
        guard head.version == ProcessingState.currentVersion else { return (nil, versionMessage) }
        guard let state = try? JSONDecoder().decode(ProcessingState.self, from: data) else { return (nil, damagedMessage) }
        return (state, nil)
    }

    /// The decision, from the state file's contents (nil: there is none) and what is on disk.
    static func plan(stateData: Data?, disk: ProcessingDisk) -> ProcessingPlan {
        guard let data = stateData else { return .nothing }
        let decoded = decode(data)
        guard let state = decoded.state else { return .cannotResume(decoded.message ?? damagedMessage) }
        return plan(state: state, disk: disk)
    }

    /// The step to run: the one after the recorded stage, or an earlier one whose output is missing.
    static func plan(state: ProcessingState, disk: ProcessingDisk) -> ProcessingPlan {
        guard let stage = ProcessingStage(rawValue: state.stage) else { return .cannotResume(stageMessage) }
        let s = state.settings
        var step = stage.nextStep.firstApplicable(s)
        while true {
            // Inputs that only the scan itself made: if they are gone, no earlier step can make them again.
            if step < .finish {
                if !disk.keyframes { return .cannotResume(inputsMessage) }
                let needPhotos = step <= .texture && s.textures && s.photoFrames > 0
                if needPhotos && !disk.photos { return .cannotResume(photosMessage) }
            }
            // Outputs of earlier steps: if one is missing, go back to the step that makes it.
            let ready: Bool
            switch step {
            case .mesh:
                if !disk.collected { return .cannotResume(inputsMessage) }
                ready = true
            case .refine:
                ready = disk.mesh
            case .texture:
                ready = disk.mesh && (!s.refines || disk.cameras)
            case .finish:
                ready = disk.mesh
            }
            if ready { return .run(step) }
            guard let back = step.previous(s) else { return .cannotResume(inputsMessage) }
            step = back
        }
    }
}

/// Reading and writing processing.json and the folder checks. Writes are atomic (temporary file, then move).
enum ProcessingStateFile {
    static func url(in folder: URL) -> URL { folder.appendingPathComponent(ProcessingFile.state) }
    static func workFolder(in folder: URL) -> URL { folder.appendingPathComponent(ProcessingFile.folder, isDirectory: true) }

    static func exists(in folder: URL) -> Bool { FileManager.default.fileExists(atPath: url(in: folder).path) }

    static func save(_ state: ProcessingState, in folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: url(in: folder), options: .atomic)
    }

    /// The state, or nil when there is none or it cannot be used (see `plan`).
    static func load(in folder: URL) -> ProcessingState? {
        guard let data = try? Data(contentsOf: url(in: folder)) else { return nil }
        return ProcessingResume.decode(data).state
    }

    static func plan(in folder: URL) -> ProcessingPlan {
        let data = try? Data(contentsOf: url(in: folder))
        return ProcessingResume.plan(stateData: data, disk: ProcessingDisk(folder: folder))
    }
}

// MARK: - Keyframe file

/// One keyframe as plain values (the app converts to and from `Keyframe`).
struct KeyframeRecord: Equatable {
    /// Index of the sharp photo (`photo_<n>.jpg`), or −1.
    var photo: Int32
    var sharpness: Float
    var fx: Float, fy: Float, cx: Float, cy: Float
    /// 16 values, column by column (simd_float4x4 order).
    var worldToCamera: [Float]
    /// 3 values.
    var cameraPosition: [Float]
    /// width × height × 3, or empty.
    var rgb: [UInt8]
    /// width × height half-precision bit patterns, or empty.
    var depth: [UInt16]
}

/// Every keyframe of a scan in one file, written once and streamed: a header, one record after the other, and an
/// end marker (a file without it is treated as damaged). Native byte order (little-endian on every Apple device).
///
///   "SCVK" magic, version, width, height, count               (5 × UInt32)
///   per record: photo (Int32), sharpness, fx, fy, cx, cy (5 × Float), worldToCamera (16 × Float),
///               cameraPosition (3 × Float), rgb count (UInt32) + bytes, depth count (UInt32) + UInt16s
///   "SCVE" end magic, count                                    (2 × UInt32)
enum KeyframeFile {
    static let magic: UInt32 = 0x4B56_4353      // "SCVK"
    static let endMagic: UInt32 = 0x4556_4353   // "SCVE"
    static let version: UInt32 = 1

    struct Header: Equatable {
        var width: Int
        var height: Int
        var count: Int
    }

    enum Failure: Error { case damaged, wrongSize, wrongCount }

    /// Streams records to a temporary file next to `url`; `finish()` moves it into place.
    final class Writer {
        let url: URL
        private let temp: URL
        private let handle: FileHandle
        private let header: Header
        private var written = 0

        init(url: URL, width: Int, height: Int, count: Int) throws {
            self.url = url
            temp = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".partial")
            header = Header(width: width, height: height, count: count)
            try? FileManager.default.removeItem(at: temp)
            guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            handle = try FileHandle(forWritingTo: temp)
            var d = Data()
            KeyframeFile.put(&d, KeyframeFile.magic)
            KeyframeFile.put(&d, KeyframeFile.version)
            KeyframeFile.put(&d, UInt32(width))
            KeyframeFile.put(&d, UInt32(height))
            KeyframeFile.put(&d, UInt32(count))
            try handle.write(contentsOf: d)
        }

        func append(_ r: KeyframeRecord) throws {
            let pixels = header.width * header.height
            guard r.worldToCamera.count == 16, r.cameraPosition.count == 3,
                  r.rgb.isEmpty || r.rgb.count == pixels * 3,
                  r.depth.isEmpty || r.depth.count == pixels else { throw Failure.wrongSize }
            guard written < header.count else { throw Failure.wrongCount }
            var d = Data()
            d.reserveCapacity(128 + r.rgb.count + 2 * r.depth.count)
            KeyframeFile.put(&d, r.photo)
            for v in [r.sharpness, r.fx, r.fy, r.cx, r.cy] { KeyframeFile.put(&d, v) }
            r.worldToCamera.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
            r.cameraPosition.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
            KeyframeFile.put(&d, UInt32(r.rgb.count))
            d.append(contentsOf: r.rgb)
            KeyframeFile.put(&d, UInt32(r.depth.count))
            r.depth.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
            try handle.write(contentsOf: d)
            written += 1
        }

        /// Writes the end marker, flushes, closes and moves the file into place.
        func finish() throws {
            guard written == header.count else { throw Failure.wrongCount }
            var d = Data()
            KeyframeFile.put(&d, KeyframeFile.endMagic)
            KeyframeFile.put(&d, UInt32(written))
            try handle.write(contentsOf: d)
            try handle.synchronize()
            try handle.close()
            let fm = FileManager.default
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: url)
            }
        }

        /// Gives up: closes and removes the temporary file.
        func cancel() {
            try? handle.close()
            try? FileManager.default.removeItem(at: temp)
        }
    }

    static func put<T>(_ d: inout Data, _ v: T) {
        withUnsafeBytes(of: v) { d.append(contentsOf: $0) }
    }

    /// Reads the file (memory-mapped) and hands each record to `each`, one at a time, so only one record's arrays
    /// are in memory beyond what `each` keeps. Records for which `include(photo)` is false are skipped without
    /// being copied out. Throws on any damage before calling `each` for the first time where it can (the end
    /// marker is checked first).
    @discardableResult
    static func read(_ url: URL, include: (Int32) -> Bool = { _ in true },
                     each: (KeyframeRecord) throws -> Void) throws -> Header {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Header in
            var reader = Reader(raw: raw)
            guard try reader.get(UInt32.self) == magic, try reader.get(UInt32.self) == version else { throw Failure.damaged }
            let width = Int(try reader.get(UInt32.self))
            let height = Int(try reader.get(UInt32.self))
            let count = Int(try reader.get(UInt32.self))
            let header = Header(width: width, height: height, count: count)
            // The end marker first: a cut-off file is refused before anything is used.
            guard raw.count >= 28 else { throw Failure.damaged }
            let tailMagic = raw.loadUnaligned(fromByteOffset: raw.count - 8, as: UInt32.self)
            let tailCount = raw.loadUnaligned(fromByteOffset: raw.count - 4, as: UInt32.self)
            guard tailMagic == endMagic, Int(tailCount) == count else { throw Failure.damaged }
            let pixels = width * height
            for _ in 0..<count {
                let photo = try reader.get(Int32.self)
                let sharpness = try reader.get(Float.self)
                let fx = try reader.get(Float.self)
                let fy = try reader.get(Float.self)
                let cx = try reader.get(Float.self)
                let cy = try reader.get(Float.self)
                let keep = include(photo)
                let pose: [Float] = try reader.floats(16)
                let position: [Float] = try reader.floats(3)
                let rgbCount = Int(try reader.get(UInt32.self))
                guard rgbCount == 0 || rgbCount == pixels * 3 else { throw Failure.damaged }
                var rgb: [UInt8] = []
                if keep { rgb = try reader.bytes(rgbCount) } else { try reader.skip(rgbCount) }
                let depthCount = Int(try reader.get(UInt32.self))
                guard depthCount == 0 || depthCount == pixels else { throw Failure.damaged }
                var depth: [UInt16] = []
                if keep { depth = try reader.halves(depthCount) } else { try reader.skip(depthCount * 2) }
                guard keep else { continue }
                try each(KeyframeRecord(photo: photo, sharpness: sharpness, fx: fx, fy: fy, cx: cx, cy: cy,
                                        worldToCamera: pose, cameraPosition: position, rgb: rgb, depth: depth))
            }
            guard try reader.get(UInt32.self) == endMagic else { throw Failure.damaged }
            return header
        }
    }

    /// Bounds-checked sequential reads from a byte buffer.
    struct Reader {
        let raw: UnsafeRawBufferPointer
        var offset = 0

        init(raw: UnsafeRawBufferPointer) { self.raw = raw }

        mutating func get<T>(_: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= raw.count else { throw Failure.damaged }
            let v = raw.loadUnaligned(fromByteOffset: offset, as: T.self)
            offset += size
            return v
        }

        mutating func floats(_ n: Int) throws -> [Float] {
            var out: [Float] = []
            out.reserveCapacity(n)
            for _ in 0..<n { out.append(try get(Float.self)) }
            return out
        }

        mutating func bytes(_ n: Int) throws -> [UInt8] {
            guard n >= 0, offset + n <= raw.count else { throw Failure.damaged }
            guard n > 0, let base = raw.baseAddress else { return [] }
            let start = base + offset
            let out = [UInt8](UnsafeRawBufferPointer(start: start, count: n))
            offset += n
            return out
        }

        mutating func halves(_ n: Int) throws -> [UInt16] {
            let size = n * 2
            guard n >= 0, offset + size <= raw.count else { throw Failure.damaged }
            guard n > 0, let base = raw.baseAddress else { return [] }
            let start = base + offset
            let out = [UInt16](unsafeUninitializedCapacity: n) { buf, count in
                if let dest = buf.baseAddress { memcpy(dest, start, size) }
                count = n
            }
            offset += size
            return out
        }

        /// Skips `n` bytes.
        mutating func skip(_ n: Int) throws {
            guard n >= 0, offset + n <= raw.count else { throw Failure.damaged }
            offset += n
        }
    }
}

// MARK: - Camera file

/// One photo keyframe's camera after refinement.
struct CameraRecord: Equatable {
    /// False for photos that fit the mesh nowhere (left out of texturing).
    var keep: Bool
    /// 16 values, column by column.
    var worldToCamera: [Float]
    /// 3 values.
    var cameraPosition: [Float]
}

/// The refined cameras, one record per photo keyframe in keyframe order:
///   "SCVC" magic, version, count (3 × UInt32); per record keep (UInt32), worldToCamera (16 × Float),
///   cameraPosition (3 × Float).
enum CameraFile {
    static let magic: UInt32 = 0x4356_4353   // "SCVC"
    static let version: UInt32 = 1

    static func encode(_ records: [CameraRecord]) -> Data {
        var d = Data()
        KeyframeFile.put(&d, magic)
        KeyframeFile.put(&d, version)
        KeyframeFile.put(&d, UInt32(records.count))
        for r in records {
            KeyframeFile.put(&d, UInt32(r.keep ? 1 : 0))
            var pose = r.worldToCamera
            if pose.count != 16 { pose = [Float](repeating: 0, count: 16) }
            var position = r.cameraPosition
            if position.count != 3 { position = [0, 0, 0] }
            pose.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
            position.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        }
        return d
    }

    static func decode(_ data: Data) throws -> [CameraRecord] {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [CameraRecord] in
            var reader = KeyframeFile.Reader(raw: raw)
            guard try reader.get(UInt32.self) == magic, try reader.get(UInt32.self) == version else {
                throw KeyframeFile.Failure.damaged
            }
            let count = Int(try reader.get(UInt32.self))
            let recordSize = 4 + 19 * 4
            guard count >= 0, raw.count == 12 + count * recordSize else { throw KeyframeFile.Failure.damaged }
            var out: [CameraRecord] = []
            out.reserveCapacity(count)
            for _ in 0..<count {
                let keep = try reader.get(UInt32.self) != 0
                let pose = try reader.floats(16)
                let position = try reader.floats(3)
                out.append(CameraRecord(keep: keep, worldToCamera: pose, cameraPosition: position))
            }
            return out
        }
    }

    static func write(_ records: [CameraRecord], to url: URL) throws {
        try encode(records).write(to: url, options: .atomic)
    }

    static func read(_ url: URL) throws -> [CameraRecord] {
        try decode(try Data(contentsOf: url))
    }
}
