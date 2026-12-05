import AVFoundation
import CoreVideo
import CoreGraphics
import ImageIO
import SceneKit
import UIKit
import simd

// Plan G1: renders fly-through videos off-screen and encodes them as H.264 MP4 (1920 × 1080 or 1080 × 1920, 30 fps).
//
// Each maker builds its own small SceneKit scene and an `SCNRenderer`; nothing on screen is touched. Frames are made
// one at a time with `SCNRenderer.snapshot(atTime:with:antialiasingMode:)` (4× multisampling), drawn into a pixel
// buffer from the writer's pool and appended with back-pressure on `isReadyForMoreMediaData`. The snapshot route is
// slower than rendering into a Metal texture (expect roughly 10 to 25 frames a second on a recent iPhone, so a
// 40-second tour takes one to two minutes) but has far fewer moving parts. Everything here runs on one background
// thread (the caller's); the scenes are never shown, so nothing else touches them.
//
// On cancel or failure the partial file is deleted and the error carries the writer's own message.

enum FlyVideoError: LocalizedError {
    case cancelled
    case setup(String)
    case writer(String)
    case nothing(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return String(localized: "Cancelled.")
        case .setup(let s): return s
        case .writer(let s): return String(localized: "The video could not be written: \(s)")
        case .nothing(let s): return s
        }
    }
}

/// A cancel switch the UI sets and the render loop reads (any thread).
final class FlyCancel {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}

// MARK: - Writer

/// H.264 MP4 writer fed with CGImages, one frame at a time.
final class FlyVideoWriter {
    let url: URL
    let width: Int
    let height: Int
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var frameIndex: Int64 = 0

    init(url: URL, width: Int, height: Int) throws {
        self.url = url
        self.width = width
        self.height = height
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            do { try fm.removeItem(at: url) } catch {
                throw FlyVideoError.setup(String(localized: "Couldn't replace the old video: \(error.localizedDescription)"))
            }
        }
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            throw FlyVideoError.setup(String(localized: "Couldn't start the video file: \(error.localizedDescription)"))
        }
        let pixels = width * height
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: pixels * 6,                    // about 12 Mbit/s at 1080p
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoMaxKeyFrameIntervalKey: FlyVideoTiming.framesPerSecond * 2,
        ]
        let colour: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: colour,
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
        guard writer.canAdd(input) else {
            throw FlyVideoError.setup(String(localized: "This device can't write H.264 video at \(width) × \(height)."))
        }
        writer.add(input)
        guard writer.startWriting() else {
            let message = writer.error?.localizedDescription ?? "status \(writer.status.rawValue)"
            try? fm.removeItem(at: url)
            throw FlyVideoError.writer(message)
        }
        writer.startSession(atSourceTime: .zero)
    }

    private func writerError(_ fallback: String) -> FlyVideoError {
        if let e = writer.error as NSError? {
            var text = e.localizedDescription
            if let under = e.userInfo[NSUnderlyingErrorKey] as? NSError {
                text += " (" + under.localizedDescription + ", code \(under.code))"
            }
            return .writer(text)
        }
        return .writer(fallback + " (writer status \(writer.status.rawValue))")
    }

    /// Appends one frame (scaled to fill the video). Waits while the encoder is busy.
    func append(_ image: CGImage, cancel: FlyCancel) throws {
        while !input.isReadyForMoreMediaData {
            if cancel.isCancelled { throw FlyVideoError.cancelled }
            if writer.status == .failed { throw writerError("the encoder stopped") }
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard writer.status == .writing else { throw writerError("the writer is not writing") }
        guard let pool = adaptor.pixelBufferPool else { throw writerError("no pixel buffer pool") }
        var made: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &made)
        guard status == kCVReturnSuccess, let buffer = made else {
            throw FlyVideoError.writer("couldn't get a frame buffer (CoreVideo error \(status))")
        }
        try draw(image, into: buffer)
        let time = CMTime(value: frameIndex, timescale: CMTimeScale(FlyVideoTiming.framesPerSecond))
        guard adaptor.append(buffer, withPresentationTime: time) else { throw writerError("a frame was refused") }
        frameIndex += 1
    }

    private func draw(_ image: CGImage, into buffer: CVPixelBuffer) throws {
        let locked = CVPixelBufferLockBaseAddress(buffer, [])
        guard locked == kCVReturnSuccess else { throw FlyVideoError.writer("couldn't lock a frame buffer (\(locked))") }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw FlyVideoError.writer("empty frame buffer") }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let info: UInt32 = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else {
            throw FlyVideoError.writer("couldn't draw into a frame buffer")
        }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(rect)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: rect)
    }

    /// Finishes the file. Throws (and deletes it) when the writer did not complete.
    func finish() throws {
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            let error = writerError("finishing failed")
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Stops writing and deletes the partial file.
    func abandon() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Shared pieces

enum FlyVideo {
    /// Where a video for this project goes: Documents/Exports/<name>/<name><suffix>.mp4, like other exports.
    static func outputURL(projectName: String, suffix: String) throws -> URL {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let safe = projectName.components(separatedBy: bad).joined(separator: "-")
        let dir = ProjectStore.exportsRoot.appendingPathComponent(safe, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw FlyVideoError.setup(String(localized: "Couldn't make the Exports folder: \(error.localizedDescription)"))
        }
        return dir.appendingPathComponent(safe + suffix + ".mp4")
    }

    /// A picture read from disk, its longer side at most `maxPixel` (nil when it can't be read).
    static func image(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                        kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func makeRenderer(_ scene: SCNScene) throws -> SCNRenderer {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw FlyVideoError.setup(String(localized: "This device has no Metal graphics, which the video needs."))
        }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        return renderer
    }

    /// Renders one frame with the scene as it is now.
    static func snapshot(_ renderer: SCNRenderer, time: TimeInterval, width: Int, height: Int) -> CGImage? {
        let size = CGSize(width: width, height: height)
        let image = renderer.snapshot(atTime: time, with: size, antialiasingMode: .multisampling4X)
        return image.cgImage
    }

    /// Calls `progress` on the main queue, at most every 1% of the frames.
    static func report(_ k: Int, of total: Int, every step: Int, _ progress: @escaping (Double) -> Void) {
        guard k % max(1, step) == 0 || k == total - 1 else { return }
        let f = Double(k + 1) / Double(max(1, total))
        DispatchQueue.main.async { progress(f) }
    }
}

// MARK: - Tour video

/// Moves through a tour's stitched stops in the order they were taken: a slow pan at each (from the direction of
/// arrival toward the next stop, see `TourPanPlan`) and a cross-fade to the next. Two spheres as in the viewer
/// (`PanoSceneController`), each stop's sphere turned by its `rotation` exactly as the viewer does. At most two
/// panoramas are held at once (the one showing and the next), each scaled to at most 4096 pixels wide.
enum TourVideoMaker {
    static let maxPanoramaWidth = 4096

    /// Stitched stops in capture order, with their panorama files (stops whose file is missing are left out).
    static func stops(folder: URL) -> [(stop: TourStop, url: URL)] {
        guard let tour = Tour.load(folder) else { return [] }
        var out: [(stop: TourStop, url: URL)] = []
        for stop in tour.stops where stop.stitched {
            let url = folder.appendingPathComponent(stop.folderName, isDirectory: true)
                .appendingPathComponent(TourStop.panoramaName)
            if FileManager.default.fileExists(atPath: url.path) { out.append((stop, url)) }
        }
        return out
    }

    /// Writes the video and returns its file. Runs on the calling (background) thread; `progress` is called on the
    /// main queue with 0...1.
    static func make(folder: URL, name: String, shape: FlyVideoShape, cancel: FlyCancel,
                     progress: @escaping (Double) -> Void) throws -> URL {
        let list = stops(folder: folder)
        guard !list.isEmpty else { throw FlyVideoError.nothing(String(localized: "This tour has no stitched stops yet.")) }
        let positions: [SIMD3<Float>] = list.map { $0.stop.point }
        let rotations: [Float] = list.map { $0.stop.rotation }
        let pans = TourPanPlan.plan(positions: positions, rotations: rotations)
        let frames = FlyVideoTiming.frameCount(seconds: TourPanPlan.duration(pans))

        // The scene: two spheres and a camera, as in the viewer.
        let scene = SCNScene()
        scene.background.contents = UIColor.black
        let front = SCNNode(geometry: PanoSceneController.sphere(radius: 10))
        let next = SCNNode(geometry: PanoSceneController.sphere(radius: 9.6))
        front.renderingOrder = -10
        next.renderingOrder = -9
        next.opacity = 0
        scene.rootNode.addChildNode(front)
        scene.rootNode.addChildNode(next)
        let camera = SCNCamera()
        // Vertical field of view: the viewer's 75° on a portrait screen; landscape video looks better a bit narrower.
        let baseFOV: CGFloat = shape == .portrait ? 75 : 60
        camera.fieldOfView = baseFOV
        camera.zNear = 0.05
        camera.zFar = 200
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)
        let renderer = try FlyVideo.makeRenderer(scene)
        renderer.pointOfView = cameraNode

        let url = try FlyVideo.outputURL(projectName: name, suffix: "-tour")
        let writer = try FlyVideoWriter(url: url, width: shape.width, height: shape.height)
        var frontStop = -1
        var nextStop = -1
        var frontImage: CGImage?
        var nextImage: CGImage?
        do {
            for k in 0..<frames {
                if cancel.isCancelled { throw FlyVideoError.cancelled }
                try autoreleasepool {
                    let f = TourPanPlan.frame(at: FlyVideoTiming.time(ofFrame: k), pans: pans)
                    // The stop showing: take it over from the fading sphere when it is already there.
                    if frontStop != f.stop {
                        if nextStop == f.stop, let img = nextImage {
                            frontImage = img
                        } else {
                            frontImage = nil
                            frontImage = FlyVideo.image(list[f.stop].url, maxPixel: maxPanoramaWidth)
                        }
                        nextImage = nil
                        nextStop = -1
                        frontStop = f.stop
                        guard frontImage != nil else {
                            throw FlyVideoError.nothing(String(localized: "Couldn't read the panorama of stop \(f.stop + 1)."))
                        }
                    }
                    // The next stop only while fading to it.
                    let fading = f.mix > 0 && f.stop + 1 < list.count
                    if fading && nextStop != f.stop + 1 {
                        nextImage = FlyVideo.image(list[f.stop + 1].url, maxPixel: maxPanoramaWidth)
                        nextStop = f.stop + 1
                        guard nextImage != nil else {
                            throw FlyVideoError.nothing(String(localized: "Couldn't read the panorama of stop \(f.stop + 2)."))
                        }
                    }
                    SCNTransaction.begin()
                    SCNTransaction.disableActions = true
                    front.geometry?.firstMaterial?.diffuse.contents = frontImage
                    front.eulerAngles.y = list[f.stop].stop.rotation
                    if fading {
                        next.geometry?.firstMaterial?.diffuse.contents = nextImage
                        next.eulerAngles.y = list[f.stop + 1].stop.rotation
                        next.opacity = CGFloat(f.mix)
                    } else {
                        next.opacity = 0
                        next.geometry?.firstMaterial?.diffuse.contents = nil
                    }
                    let yaw = TourPanPlan.cameraYaw(forHeading: f.heading)
                    cameraNode.eulerAngles = SCNVector3(0, yaw, 0)
                    camera.fieldOfView = baseFOV * CGFloat(f.zoom)
                    SCNTransaction.commit()
                    SCNTransaction.flush()
                    let time = FlyVideoTiming.time(ofFrame: k)
                    guard let image = FlyVideo.snapshot(renderer, time: time, width: shape.width, height: shape.height) else {
                        throw FlyVideoError.writer("a frame could not be rendered")
                    }
                    try writer.append(image, cancel: cancel)
                }
                FlyVideo.report(k, of: frames, every: frames / 100, progress)
            }
            front.geometry?.firstMaterial?.diffuse.contents = nil
            next.geometry?.firstMaterial?.diffuse.contents = nil
            try writer.finish()
        } catch {
            writer.abandon()
            throw error
        }
        return url
    }
}

// MARK: - Model video (Space and Room scans)

/// Glides through the views set in the 3D viewer (`FlyPath`), rendering the model the way the viewer shows it in
/// colour (photo textures where the scan has them, dollhouse culling, room walls hidden when the camera is outside
/// them). Photo textures are capped at 4096 pixels (2048 with more than four pages) to keep graphics memory down,
/// since the viewer's own copy is still open behind the video sheet.
enum ModelVideoMaker {
    /// Builds the scene as the viewer does for "Colour" shading (ProjectDetailView.rebuildScene). Nil when the scan's
    /// files can't be read. Background thread.
    static func scene(kind: ScanKind, folder: URL) -> SCNScene? {
        if kind == .object {
            return try? SCNScene(url: folder.appendingPathComponent(ProjectFile.model), options: nil)
        }
        if kind == .room {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(ProjectFile.plan)),
                  let plan = try? JSONDecoder().decode(PlanModel.self, from: data) else { return nil }
            return SceneExport.roomScene(plan, wireframe: false)
        }
        if let t = try? TexturedMesh(contentsOf: folder.appendingPathComponent(ProjectFile.textured)), !t.pages.isEmpty {
            let scene = SceneExport.texturedScene(t, folder: folder, wireframe: false, dollhouse: true)
            let live = t.pages.filter { !$0.indices.isEmpty }.count
            capTextures(scene, maxPixel: live > 4 ? 2048 : 4096)
            return scene
        }
        guard var m = try? MeshData(contentsOf: folder.appendingPathComponent(ProjectFile.mesh)), !m.isEmpty else { return nil }
        if m.triangleCount > 1_500_000 { m = m.simplified(cell: 0.03) }
        return SceneExport.scene(parts: [("Scan", m)], wireframe: false, dollhouse: true)
    }

    /// Replaces textures given as files with smaller pictures read now.
    private static func capTextures(_ scene: SCNScene, maxPixel: Int) {
        scene.rootNode.enumerateHierarchy { node, _ in
            guard let materials = node.geometry?.materials else { return }
            for mat in materials {
                guard let url = mat.diffuse.contents as? URL else { continue }
                if let small = FlyVideo.image(url, maxPixel: maxPixel) { mat.diffuse.contents = small }
            }
        }
    }

    /// Writes the video and returns its file. Runs on the calling (background) thread; `progress` is called on the
    /// main queue with 0...1 once rendering starts.
    static func make(kind: ScanKind, folder: URL, name: String, views: [CameraPose], secondsPerSegment: Double,
                     shape: FlyVideoShape, cancel: FlyCancel, progress: @escaping (Double) -> Void) throws -> URL {
        guard let path = FlyPath(views, secondsPerSegment: secondsPerSegment) else {
            throw FlyVideoError.nothing(String(localized: "Add at least two views to make a video."))
        }
        guard let scene = scene(kind: kind, folder: folder) else {
            throw FlyVideoError.nothing(String(localized: "Couldn't read this scan's model."))
        }
        if cancel.isCancelled { throw FlyVideoError.cancelled }
        scene.background.contents = UIColor(white: 0.08, alpha: 1)
        let camera = SCNCamera()
        camera.zNear = 0.03
        camera.zFar = 500
        camera.categoryBitMask = -1
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)
        let renderer = try FlyVideo.makeRenderer(scene)
        renderer.autoenablesDefaultLighting = true
        renderer.pointOfView = cameraNode
        let walls: [WallNode] = scene.rootNode.childNodes.compactMap { $0 as? WallNode }

        let frames = FlyVideoTiming.frameCount(seconds: path.duration)
        let url = try FlyVideo.outputURL(projectName: name, suffix: "-flythrough")
        let writer = try FlyVideoWriter(url: url, width: shape.width, height: shape.height)
        do {
            for k in 0..<frames {
                if cancel.isCancelled { throw FlyVideoError.cancelled }
                try autoreleasepool {
                    let time = FlyVideoTiming.time(ofFrame: k)
                    let pose = path.sample(at: time)
                    SCNTransaction.begin()
                    SCNTransaction.disableActions = true
                    // Views are in the root's coordinates (the viewer never moves the root), and the camera is the
                    // root's child, so its local pose is the view's.
                    cameraNode.simdPosition = pose.position
                    cameraNode.simdOrientation = pose.orientation
                    camera.fieldOfView = CGFloat(pose.fov)
                    let eye: SIMD3<Float> = cameraNode.simdWorldPosition
                    for wall in walls {
                        let hide = simd_dot(eye - wall.center, wall.outward) > 0
                        if wall.isHidden != hide { wall.isHidden = hide }
                    }
                    SCNTransaction.commit()
                    SCNTransaction.flush()
                    guard let image = FlyVideo.snapshot(renderer, time: time, width: shape.width, height: shape.height) else {
                        throw FlyVideoError.writer("a frame could not be rendered")
                    }
                    try writer.append(image, cancel: cancel)
                }
                FlyVideo.report(k, of: frames, every: frames / 100, progress)
            }
            try writer.finish()
        } catch {
            writer.abandon()
            throw error
        }
        return url
    }
}
