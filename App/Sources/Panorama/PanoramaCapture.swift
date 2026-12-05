import SwiftUI
import ARKit
import RealityKit
import CoreImage
import AVFoundation

/// Guided 360 capture. Dots float around the user where photos are needed; lining the centre circle up with a
/// dot and holding still takes a full-resolution photo. ARKit tracks where the phone points (gyro plus camera),
/// and each photo is saved with that direction for the stitcher.
final class PanoramaCaptureModel: NSObject, ObservableObject, ARSessionDelegate {
    struct Target {
        let yaw: Double          // degrees, relative to where the user first faced
        let pitch: Double        // degrees, up positive
        var done = false
    }

    /// 12 at the horizon, 8 looking up, 8 looking down, then straight up and straight down. With the phone
    /// held upright the main camera sees about 54° across and 69° up and down, so neighbours overlap by
    /// about a third, which the stitcher needs to line them up.
    static func layout() -> [Target] {
        var t: [Target] = []
        for k in 0..<12 { t.append(Target(yaw: Double(k) * 30, pitch: 0)) }
        for k in 0..<8 { t.append(Target(yaw: Double(k) * 45 + 22.5, pitch: 45)) }
        for k in 0..<8 { t.append(Target(yaw: Double(k) * 45 + 22.5, pitch: -45)) }
        t.append(Target(yaw: 0, pitch: 89))
        t.append(Target(yaw: 0, pitch: -89))
        return t
    }

    /// A lighter set for tours: 12 at the horizon and 4 each looking up and down (20 photos). Still covers
    /// the whole sphere, with less overlap.
    static func quickLayout() -> [Target] {
        var t: [Target] = []
        for k in 0..<12 { t.append(Target(yaw: Double(k) * 30, pitch: 0)) }
        for k in 0..<4 { t.append(Target(yaw: Double(k) * 90 + 45, pitch: 55)) }
        for k in 0..<4 { t.append(Target(yaw: Double(k) * 90 + 45, pitch: -55)) }
        return t
    }

    @Published private(set) var targets = PanoramaCaptureModel.layout()
    /// False between the stops of a tour: the camera keeps tracking, but no dots are shown and nothing is taken.
    @Published private(set) var capturing = true
    @Published private(set) var tracking = false
    /// Where the camera is now (ARKit world), for the tour's map.
    @Published private(set) var cameraPosition = SIMD3<Float>(0, 0, 0)
    @Published private(set) var cameraHeading: Double = 0
    private var positionSum = SIMD3<Float>(0, 0, 0)
    private var lastPublished: TimeInterval = 0
    /// Tours: where the camera went between stops since `restartPath(at:)`, a point every `pathStep` metres.
    /// Recorded only while no 360 is being taken and tracking is normal. Not published (the map redraws with
    /// `cameraPosition`). Main thread.
    private(set) var walkedPath: [SIMD3<Float>] = []
    private var recordingPath = false
    static let pathStep: Float = 0.25
    private static let pathLimit = 40_000
    @Published private(set) var shotsTaken = 0
    @Published private(set) var hold: Double = 0             // 0…1 while lined up and still
    @Published private(set) var arrow: Double?               // radians clockwise from up, toward the next dot
    @Published private(set) var started = false
    @Published private(set) var moved = false
    /// How far the phone is from the spot this 360 is being taken from, in metres: x to the user's right,
    /// y up, z ahead. Nil until the first photo fixes the spot.
    @Published private(set) var spotOffset: SIMD3<Float>?
    private var lastOffsetTime: TimeInterval = 0
    @Published private(set) var tooFast = false
    /// Plan E3: ARKit's light estimate is low (see `LowLightGate`), and whether the torch is on.
    @Published private(set) var tooDark = false
    @Published private(set) var torchOn = false
    private var lowLight = LowLightGate()
    @Published var errorMessage: String?

    let arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
    private(set) var folder: URL

    private var origin: SIMD3<Float>?
    private var yaw0: Double = 0
    private var anchor: AnchorEntity?
    /// Holds the dots and is moved with the camera every frame, so a dot always marks a direction to point
    /// the phone in, and sits in the circle exactly when the phone points that way, wherever the phone is.
    private var holder: Entity?
    private var spotFixed = false
    private var dots: [ModelEntity] = []
    private var highlighted = -1
    private var shots: [PanoShot] = []
    private var alignedSince: TimeInterval?
    private var lastForward: SIMD3<Float>?
    private var lastTime: TimeInterval = 0
    private var busy = false
    private var exposureLocked = false
    /// How fast the phone turned at the last frame (degrees a second), while capturing.
    private var lastSpeed = 0.0
    /// Plan C1: a darker photo being taken; nil otherwise. While set, the camera may be in the dark state.
    private var darkStep: DarkStep?
    private let writer = DispatchQueue(label: "scanvas.pano.writer", qos: .userInitiated)
    private let ciContext = CIContext()

    private static let alignDegrees = 3.5
    /// Further than this from the spot, the photos stop lining up and the user is asked to come back.
    static let spotLimit: Float = 0.25
    private static let holdSeconds = 0.4

    // MARK: Bright windows (plan C1)

    /// Settings switch "Bright windows (two exposures)", on by default. Also read by `PanoramaBuilder`.
    static let brightWindowsKey = "panoBrightWindows"
    static var brightWindows: Bool { UserDefaults.standard.object(forKey: brightWindowsKey) as? Bool ?? true }
    /// The darker photo is taken only while the phone turns slower than this (degrees a second); both photos
    /// share the normal one's direction.
    static let darkStillSpeed = 12.0
    /// How much darker (stops).
    static let darkStops = 2.0
    /// Longest wait for the camera to report the darker exposure applied (seconds); after that the dot gets no
    /// darker photo.
    static let darkApplyTimeout = 0.6

    /// The exposure to go back to, and what to do with the darker photo.
    private struct DarkStep {
        var token: UUID
        var duration: CMTime
        var iso: Float
        var mode: AVCaptureDevice.ExposureMode
        var ratio: Double
        var shooting = false
        var done: (CVPixelBuffer?, Double) -> Void
    }

    init(folder: URL) {
        self.folder = folder
        super.init()
    }

    // MARK: Tours: several stops in one tracked session

    /// Starts tracking without capturing anything yet (the user walks to the first spot). With `worldMap` (plan B5,
    /// adding stops to a tour) ARKit first tries to find its place in that map: tracking reports "relocalizing"
    /// (`sawRelocalizing`) until it does, then normal, in the map's coordinates.
    func startIdle(worldMap: ARWorldMap? = nil) {
        capturing = false
        runSession(worldMap: worldMap)
    }

    /// Plan B5: true once ARKit reported "relocalizing" since the session last started. Main thread.
    private(set) var sawRelocalizing = false

    /// Starts a new 360 at the spot where the phone is now.
    func beginStop(folder: URL, targets: [Target]) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
        removeDots()
        self.targets = targets
        shots = []
        shotsTaken = 0
        positionSum = .zero
        origin = nil
        highlighted = -1
        alignedSince = nil
        hold = 0
        arrow = nil
        started = false
        moved = false
        spotFixed = false
        spotOffset = nil
        endDarkStep()
        setExposureLock(false)
        capturing = true
    }

    /// Ends the current stop. Returns where it was taken (the average camera position of its photos) and an
    /// anchor ARKit will keep correcting, or nil if no photo was saved.
    func endStop() -> (position: SIMD3<Float>, anchor: UUID)? {
        capturing = false
        removeDots()
        endDarkStep()
        setExposureLock(false)
        hold = 0
        arrow = nil
        guard !shots.isEmpty else { return nil }
        let p = positionSum / Float(shots.count)
        var t = matrix_identity_float4x4
        t.columns.3 = SIMD4(p.x, p.y, p.z, 1)
        let a = ARAnchor(name: "scanvas-stop", transform: t)
        arView.session.add(anchor: a)
        return (p, a.identifier)
    }

    /// Where ARKit now places the anchors left at the stops (it moves them when it corrects its map).
    func anchorTransforms() -> [UUID: simd_float4x4] {
        var out: [UUID: simd_float4x4] = [:]
        for a in arView.session.currentFrame?.anchors ?? [] where a.name == "scanvas-stop" { out[a.identifier] = a.transform }
        return out
    }

    /// Which way the phone points now, as a heading (radians, atan2(x, -z): 0 is this session's -z, the
    /// stitcher's convention). Nil while tracking isn't normal or when the phone points steeply up or down.
    func currentHeading() -> Double? {
        guard let frame = arView.session.currentFrame, case .normal = frame.camera.trackingState else { return nil }
        let t = frame.camera.transform
        let forward = SIMD3<Float>(-t.columns.2.x, -t.columns.2.y, -t.columns.2.z)
        guard abs(forward.y) < 0.85 else { return nil }
        return atan2(Double(forward.x), Double(-forward.z))
    }

    private func removeDots() {
        if let anchor { arView.scene.removeAnchor(anchor) }
        anchor = nil
        holder = nil
        dots = []
    }

    /// Starts recording a new stretch of walked path from `start` (the stop just taken).
    func restartPath(at start: SIMD3<Float>) {
        walkedPath = [start]
        recordingPath = true
    }

    /// The path recorded since `restartPath(at:)`, and clears it.
    func takePath() -> [SIMD3<Float>] {
        let path = walkedPath
        walkedPath = []
        return path
    }

    private func recordPath(_ position: SIMD3<Float>) {
        guard recordingPath, walkedPath.count < Self.pathLimit else { return }
        if let last = walkedPath.last, simd_distance(last, position) < Self.pathStep { return }
        walkedPath.append(position)
    }

    var allDone: Bool { !targets.contains { !$0.done } }

    func start() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            errorMessage = String(localized: "Couldn't make a folder for the photos: \(error.localizedDescription)")
            return
        }
        runSession()
    }

    private func runSession(worldMap: ARWorldMap? = nil) {
        let config = ARWorldTrackingConfiguration()
        if let format = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = format
        }
        config.initialWorldMap = worldMap
        sawRelocalizing = false
        arView.session.delegate = self
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        endDarkStep()
        setTorch(false)
        setExposureLock(false)
        arView.session.pause()
    }

    deinit {
        // Never leave the camera dark (main thread normally; the device calls are safe from any thread).
        if let step = darkStep { restoreExposure(step) }
    }

    /// Plan E3. Main thread. The first photo of a 360 locks exposure; switching the torch after that unlocks it,
    /// so the next photo locks it again for the new light (earlier photos keep theirs; the stitcher evens out
    /// brightness between photos).
    func setTorch(_ on: Bool) {
        guard on != torchOn, Torch.set(on) else { return }
        torchOn = on
        if exposureLocked && capturing { setExposureLock(false) }
    }

    // MARK: Directions

    /// World direction of a target (ARKit: y up, "forward" is -z).
    private func direction(_ t: Target) -> SIMD3<Float> {
        let h = yaw0 + t.yaw * .pi / 180, p = t.pitch * .pi / 180
        return SIMD3(Float(cos(p) * sin(h)), Float(sin(p)), Float(-cos(p) * cos(h)))
    }

    private func placeDots(at origin: SIMD3<Float>) {
        let a = AnchorEntity(world: SIMD3<Float>(0, 0, 0))
        let h = Entity()
        h.position = origin
        a.addChild(h)
        dots = targets.map { t in
            let dot = ModelEntity(mesh: .generateSphere(radius: 0.035), materials: [UnlitMaterial(color: .white)])
            dot.position = direction(t) * 1.5
            h.addChild(dot)
            return dot
        }
        arView.scene.addAnchor(a)
        anchor = a
        holder = h
    }

    private func paint(_ i: Int) {
        guard dots.indices.contains(i) else { return }
        let colour: UIColor = targets[i].done ? .systemGreen : (i == highlighted ? .systemYellow : .white)
        dots[i].model?.materials = [UnlitMaterial(color: colour)]
        dots[i].scale = SIMD3(repeating: targets[i].done ? 0.6 : (i == highlighted ? 1.4 : 1))
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let now = frame.timestamp
        // Read before the tracking check: in the dark tracking is often limited, and that is when this matters.
        let intensity: Double? = frame.lightEstimate.map { Double($0.ambientIntensity) }
        // Frames taken at the darker exposure (plan C1) would trip the warning.
        if darkStep == nil && lowLight.update(intensity, at: now) { tooDark = lowLight.dark }
        guard case .normal = frame.camera.trackingState else {
            alignedSince = nil
            if hold != 0 { hold = 0 }
            if tracking { tracking = false }
            return
        }
        if !tracking { tracking = true }
        let t = frame.camera.transform
        let position = SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let forward = -SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        if now - lastPublished > 0.2 {
            lastPublished = now
            cameraPosition = position
            cameraHeading = atan2(Double(forward.x), Double(-forward.z))
        }
        guard capturing else {
            recordPath(position)
            lastForward = forward
            lastTime = now
            return
        }
        if origin == nil {
            origin = position
            yaw0 = atan2(Double(forward.x), Double(-forward.z))
            placeDots(at: position)
            started = true
        }
        holder?.position = position
        if spotFixed, let origin {
            let d = position - origin
            let away = simd_length(d) > Self.spotLimit
            if away != moved { moved = away }
            if now - lastOffsetTime > 0.07 {
                lastOffsetTime = now
                // The screen's right edge stays level while the phone tilts up and down, so it gives a steady
                // "right" and "ahead" even when the camera looks at the ceiling or the floor.
                var right = SIMD3<Float>(t.columns.1.x, 0, t.columns.1.z)
                let n = simd_length(right)
                right = n > 0.2 ? right / n : SIMD3<Float>(Float(cos(cameraHeading)), 0, Float(sin(cameraHeading)))
                let ahead = simd_cross(SIMD3<Float>(0, 1, 0), right)
                spotOffset = SIMD3<Float>(simd_dot(d, right), d.y, simd_dot(d, ahead))
            }
        } else {
            // Until the first photo is taken the spot is wherever the phone is.
            origin = position
        }

        // How fast the phone is turning (degrees a second).
        var speed = 0.0
        if let last = lastForward, now > lastTime {
            speed = Double(acos(max(-1, min(1, simd_dot(last, forward))))) * 180 / .pi / (now - lastTime)
        }
        lastForward = forward
        lastTime = now
        let fast = speed > 60
        if fast != tooFast { tooFast = fast }
        lastSpeed = speed
        // Moving while a darker photo is pending: skip it for this dot.
        if let step = darkStep, !step.shooting, speed >= Self.darkStillSpeed { endDarkStep() }

        // The pending dot nearest to where the camera points.
        var next = -1
        var best: Float = -2
        for (i, target) in targets.enumerated() where !target.done {
            let d = simd_dot(direction(target), forward)
            if d > best { best = d; next = i }
        }
        if next != highlighted {
            let old = highlighted
            highlighted = next
            paint(old)
            paint(next)
        }
        guard next >= 0 else { arrow = nil; return }
        let off = Double(acos(max(-1, min(1, best)))) * 180 / .pi

        // An arrow when the dot is out of view. Camera axes: x along the sensor's long side, which points down
        // the screen when the phone is upright; y points to the screen's right.
        if off > 22 {
            let c = simd_transpose(simd_float3x3(SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z),
                                                 SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z),
                                                 SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z))) * direction(targets[next])
            let right = Double(c.y), up = Double(-c.x)
            arrow = atan2(right, up)
        } else if arrow != nil {
            arrow = nil
        }

        // Lined up and still: count down, then take the photo.
        if off < Self.alignDegrees && speed < 12 && !busy {
            if alignedSince == nil { alignedSince = now }
            let h = min(1, (now - (alignedSince ?? now)) / Self.holdSeconds)
            hold = h
            if h >= 1 { capture(next) }
        } else {
            alignedSince = nil
            if hold != 0 { hold = 0 }
        }
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        if case .limited(.relocalizing) = camera.trackingState { sawRelocalizing = true }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.endDarkStep()
            self.errorMessage = String(localized: "The camera stopped: \(error.localizedDescription)")
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        DispatchQueue.main.async { self.endDarkStep() }
    }

    // MARK: Taking a photo

    private func capture(_ index: Int) {
        busy = true
        alignedSince = nil
        hold = 0
        arView.session.captureHighResolutionFrame { [weak self] frame, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if let frame = frame ?? self.arView.session.currentFrame {
                    self.save(frame, for: index)
                } else {
                    self.busy = false
                }
            }
        }
    }

    private func save(_ frame: ARFrame, for index: Int) {
        let buffer = frame.capturedImage
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let k = frame.camera.intrinsics
        let res = frame.camera.imageResolution
        let sx = Double(w) / Double(res.width), sy = Double(h) / Double(res.height)
        let t = frame.camera.transform
        let r = simd_double3x3(columns: (SIMD3(Double(t.columns.0.x), Double(t.columns.0.y), Double(t.columns.0.z)),
                                         SIMD3(Double(t.columns.1.x), Double(t.columns.1.y), Double(t.columns.1.z)),
                                         SIMD3(Double(t.columns.2.x), Double(t.columns.2.y), Double(t.columns.2.z))))
        let name = String(format: "shot_%02d.jpg", shots.count)
        var shot = PanoShot(file: name, width: w, height: h,
                            fx: Double(k[0][0]) * sx, fy: Double(k[1][1]) * sy,
                            cx: Double(k[2][0]) * sx, cy: Double(k[2][1]) * sy,
                            rotation: [Double](repeating: 0, count: 9))
        shot.matrix = r

        guard capturing, targets.indices.contains(index) else { busy = false; return }
        // Plan C1: a window or lamp blows out more than a little of this photo, so a darker one follows.
        let wantDark = Self.brightWindows && Self.clippedShare(buffer) > PanoramaStitcher.brightClipShare
        targets[index].done = true
        paint(index)
        shotsTaken += 1
        let here = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        positionSum += here
        if !spotFixed {
            // The first photo fixes the spot the rest should be taken from.
            origin = here
            spotFixed = true
            spotOffset = SIMD3<Float>(0, 0, 0)
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        // The first photo sets the exposure; the rest use the same, so their brightness matches.
        if !exposureLocked { setExposureLock(true) }

        let url = folder.appendingPathComponent(name)
        let job = SaveJob(shot: shot, index: index, url: url)
        let image = CIImage(cvPixelBuffer: buffer)
        writer.async { [weak self] in
            guard let self else { return }
            let ok = self.writeJPEG(image, to: url)
            DispatchQueue.main.async {
                job.normalOK = ok
                self.finishSave(job)
            }
        }
        guard wantDark else { return }
        job.waitingForDark = true
        takeDarkPhoto { [weak self] darkBuffer, ratio in
            guard let self else { return }
            guard let darkBuffer else {
                job.waitingForDark = false
                self.finishSave(job)
                return
            }
            let darkURL = url.deletingLastPathComponent().appendingPathComponent(PanoShot.darkName(for: name))
            let darkImage = CIImage(cvPixelBuffer: darkBuffer)
            self.writer.async {
                let ok = self.writeJPEG(darkImage, to: darkURL)
                DispatchQueue.main.async {
                    if ok {
                        job.shot.dark = true
                        job.shot.darkRatio = ratio
                    }
                    job.waitingForDark = false
                    self.finishSave(job)
                }
            }
        }
    }

    /// One photo on its way to disk: the normal one, and maybe a darker one (plan C1). Main thread.
    private final class SaveJob {
        var shot: PanoShot
        let index: Int
        let url: URL
        var normalOK: Bool?
        var waitingForDark = false
        init(shot: PanoShot, index: Int, url: URL) {
            self.shot = shot
            self.index = index
            self.url = url
        }
    }

    private func writeJPEG(_ image: CIImage, to url: URL) -> Bool {
        do {
            try ciContext.writeJPEGRepresentation(of: image, to: url, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
            return true
        } catch {
            return false
        }
    }

    /// Called on the main thread when either photo of a job is done; the shot is listed once both are.
    private func finishSave(_ job: SaveJob) {
        guard let ok = job.normalOK, !job.waitingForDark else { return }
        busy = false
        // The stop this photo belongs to may have ended meanwhile.
        guard job.url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path else { return }
        guard ok else {
            if job.shot.dark == true {
                try? FileManager.default.removeItem(at: job.url.deletingLastPathComponent().appendingPathComponent(PanoShot.darkName(for: job.shot.file)))
            }
            targets[job.index].done = false
            shotsTaken -= 1
            paint(job.index)
            return
        }
        shots.append(job.shot)
        writeList()
    }

    /// Share of the photo's luma that is clipped, from a sparse sample of the camera image's first plane.
    static func clippedShare(_ buffer: CVPixelBuffer) -> Double {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let video = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard full || video, CVPixelBufferGetPlaneCount(buffer) >= 1 else { return 0 }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return 0 }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        // Video range puts white at 235.
        let level: UInt8 = full ? PanoramaStitcher.clipLevel : 230
        let pointer = base.assumingMemoryBound(to: UInt8.self)
        return PanoramaStitcher.clippedFraction(UnsafePointer(pointer), width: w, height: h, rowBytes: rowBytes,
                                                step: 12, level: level)
    }

    // MARK: The darker photo (plan C1)

    /// Takes a second photo about `darkStops` darker from where the phone is now, then puts the exposure back
    /// exactly as it was. Calls `done` once on the main thread with the photo and how much darker it is, or nil
    /// when it was skipped (the phone moved, the camera can't go darker, it didn't apply in time, or the stop
    /// ended). Main thread; the exposure must already be locked (it is, after the first photo).
    private func takeDarkPhoto(_ done: @escaping (CVPixelBuffer?, Double) -> Void) {
        guard darkStep == nil, capturing, lastSpeed < Self.darkStillSpeed,
              let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera,
              device.isExposureModeSupported(.custom) else { done(nil, 0); return }
        let d0 = device.exposureDuration
        let iso0 = device.iso
        let seconds0 = CMTimeGetSeconds(d0)
        guard seconds0.isFinite, seconds0 > 0, iso0 > 0 else { done(nil, 0); return }
        let format = device.activeFormat
        let factor = pow(2.0, Self.darkStops)
        // Lower the ISO first (no change in motion blur); if it can't go low enough, shorten the exposure too.
        let iso1: Float = max(format.minISO, iso0 / Float(factor))
        let isoGain = Double(iso0 / iso1)
        let rest = factor / isoGain
        let minSeconds = CMTimeGetSeconds(format.minExposureDuration)
        let seconds1 = max(minSeconds.isFinite ? minSeconds : 0, seconds0 / rest)
        let ratio = (seconds0 * Double(iso0)) / (seconds1 * Double(iso1))
        guard ratio >= 1.5 else { done(nil, 0); return }
        let d1 = CMTime(seconds: seconds1, preferredTimescale: 1_000_000_000)
        do { try device.lockForConfiguration() } catch { done(nil, 0); return }
        let token = UUID()
        darkStep = DarkStep(token: token, duration: d0, iso: iso0, mode: device.exposureMode, ratio: ratio, done: done)
        device.setExposureModeCustom(duration: d1, iso: iso1) { [weak self] _ in
            DispatchQueue.main.async { self?.darkApplied(token) }
        }
        device.unlockForConfiguration()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.darkApplyTimeout) { [weak self] in
            guard let self, let step = self.darkStep, step.token == token, !step.shooting else { return }
            self.endDarkStep()          // didn't apply in time
        }
    }

    /// The camera reports the darker exposure in effect: take the photo if the phone is still still.
    private func darkApplied(_ token: UUID) {
        guard var step = darkStep, step.token == token, !step.shooting else { return }
        guard capturing, lastSpeed < Self.darkStillSpeed else { endDarkStep(); return }
        step.shooting = true
        darkStep = step
        arView.session.captureHighResolutionFrame { [weak self] frame, _ in
            DispatchQueue.main.async {
                guard let self, let current = self.darkStep, current.token == token else { return }
                let still = self.lastSpeed < Self.darkStillSpeed
                self.endDarkStep(with: still ? frame?.capturedImage : nil)
            }
        }
    }

    /// Ends the darker photo (if one is under way): puts the exposure back, then reports to its caller. Safe to
    /// call at any time; every exit path (stop, end of a stop, errors, the screen closing) goes through here.
    private func endDarkStep(with photo: CVPixelBuffer? = nil) {
        guard let step = darkStep else { return }
        darkStep = nil
        restoreExposure(step)
        step.done(photo, photo == nil ? 0 : step.ratio)
    }

    /// Back to the exposure before the darker photo: the same duration and ISO, held fixed (the locked state the
    /// first photo set). If the camera was on automatic, back to automatic.
    private func restoreExposure(_ step: DarkStep) {
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera,
              (try? device.lockForConfiguration()) != nil else { return }
        if step.mode == .locked || step.mode == .custom {
            device.setExposureModeCustom(duration: step.duration, iso: step.iso, completionHandler: nil)
        } else if device.isExposureModeSupported(step.mode) {
            device.exposureMode = step.mode
        }
        device.unlockForConfiguration()
    }

    /// Saved after every photo, so nothing is lost if the app is closed half way.
    private func writeList() {
        let capture = PanoCapture(shots: shots)
        if let data = try? JSONEncoder().encode(capture) {
            try? data.write(to: folder.appendingPathComponent(PanoramaBuilder.listName), options: .atomic)
        }
    }

    var savedShots: Int { shots.count }
    var isSaving: Bool { busy }

    private func setExposureLock(_ on: Bool) {
        // A darker photo in progress is ended first, so it can't put its exposure back over this change.
        if darkStep != nil { endDarkStep() }
        guard on != exposureLocked, let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera else { return }
        do {
            try device.lockForConfiguration()
            if on {
                if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
            } else {
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
            }
            device.unlockForConfiguration()
            exposureLocked = on
        } catch {}
    }
}

/// The on-screen guidance shared by the 360 photo and tour capture screens.
enum PanoGuide {
    static func message(_ model: PanoramaCaptureModel) -> String {
        if !model.started { return dark(model) ? darkMessage : String(localized: "Hold the phone upright and move it a little to start") }
        if model.moved { return String(localized: "Bring the phone back to the spot: move the dot into the ring") }
        if model.tooFast { return String(localized: "Turn more slowly") }
        if dark(model) && !model.allDone { return darkMessage }
        if model.allDone { return String(localized: "All done") }
        if model.arrow != nil { return String(localized: "Turn toward the yellow dot") }
        if model.shotsTaken == 0 { return String(localized: "Put the yellow dot in the circle and hold still") }
        return String(localized: "Next dot. Turn around your phone, not your body, for the best result")
    }

    /// Plan E3: shown in the guide message while it's too dark and the torch is off.
    static let darkMessage = String(localized: "Too dark for good photos")
    static func dark(_ model: PanoramaCaptureModel) -> Bool { model.tooDark && !model.torchOn }

    /// The torch switch beside the guide message: shown while it's too dark, and kept while the torch is on.
    struct TorchSwitch: View {
        @ObservedObject var model: PanoramaCaptureModel
        var body: some View {
            if Torch.isAvailable && (model.tooDark || model.torchOn) {
                TorchButton(on: model.torchOn) { model.setTorch(!model.torchOn) }
            }
        }
    }

    struct Reticle: View {
        @ObservedObject var model: PanoramaCaptureModel
        var body: some View {
            ZStack {
                Circle().stroke(.white.opacity(0.9), lineWidth: 3).frame(width: 64, height: 64)
                Circle().trim(from: 0, to: model.hold).stroke(.green, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(-90)).frame(width: 64, height: 64)
                if let a = model.arrow {
                    Image(systemName: "arrow.up").font(.system(size: 34, weight: .bold)).foregroundStyle(.yellow)
                        .offset(y: -78).rotationEffect(.radians(a))
                }
            }
            .allowsHitTesting(false)
            // Plan E4: the arrow's angle is physical; never mirrored in a right-to-left language.
            .environment(\.layoutDirection, .leftToRight)
        }
    }
}

/// Always on screen while a 360 is being taken: a ring for the spot the first photo was taken from and a dot
/// for the phone, like a spirit level. The bar on the right is the phone's height.
struct SpotGuide: View {
    @ObservedObject var model: PanoramaCaptureModel
    private let range: Float = 0.3      // metres from the centre to the edge

    /// The line under the guide (plan E4: a function, so each text is looked up in Localizable).
    private func spotText(_ unset: Bool, _ all: Float) -> String {
        if unset { return String(localized: "Spot set by first photo") }
        if all < 0.08 { return String(localized: "On the spot") }
        let cm: Int = Int((all * 100).rounded())
        return String(localized: "\(cm) cm off")
    }

    var body: some View {
        let o = model.spotOffset
        let flat = o.map { simd_length(SIMD2<Float>($0.x, $0.z)) } ?? 0
        let all = o.map { simd_length($0) } ?? 0
        let tint: Color = o == nil ? .white : (all < 0.08 ? .green : (all < PanoramaCaptureModel.spotLimit ? .yellow : .orange))
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(.black.opacity(0.35))
                    Circle().stroke(.white.opacity(0.5), lineWidth: 1)
                    Circle().stroke(.white.opacity(0.9), lineWidth: 2).frame(width: 30, height: 30)
                    Path { p in
                        p.move(to: CGPoint(x: 48, y: 4)); p.addLine(to: CGPoint(x: 48, y: 92))
                        p.move(to: CGPoint(x: 4, y: 48)); p.addLine(to: CGPoint(x: 92, y: 48))
                    }.stroke(.white.opacity(0.25), lineWidth: 1)
                    if let o {
                        let k = flat > range ? range / flat : 1
                        Circle().fill(tint).frame(width: 16, height: 16)
                            .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 1))
                            .offset(x: CGFloat(o.x * k / range) * 40, y: CGFloat(-o.z * k / range) * 40)
                    }
                }
                .frame(width: 96, height: 96)
                ZStack {
                    Capsule().fill(.black.opacity(0.35)).frame(width: 12, height: 96)
                    Rectangle().fill(.white.opacity(0.9)).frame(width: 18, height: 2)
                    if let o {
                        let v = max(-range, min(range, o.y))
                        Capsule().fill(tint).frame(width: 18, height: 8)
                            .overlay(Capsule().stroke(.black.opacity(0.5), lineWidth: 1))
                            .offset(y: CGFloat(-v / range) * 44)
                    }
                }
                .frame(width: 18, height: 96)
            }
            // Plan E4: the dot moves right when the phone moves right, in every language; the height bar stays on
            // the right.
            .environment(\.layoutDirection, .leftToRight)
            Text(spotText(o == nil, all))
                .font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(tint)
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .animation(.linear(duration: 0.08), value: o)
        .allowsHitTesting(false)
    }
}

struct PanoARContainer: UIViewRepresentable {
    let arView: ARView
    func makeUIView(context: Context) -> ARView { arView }
    func updateUIView(_ uiView: ARView, context: Context) {}
}

struct PanoramaCaptureView: View {
    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: PanoramaCaptureModel
    @State private var building = false
    @State private var progress = 0.0
    @State private var step = String(localized: "Stitching")
    /// Kept as state, like TourCaptureView's: the home screen makes a new project value (with a new id) every time
    /// it redraws (for example after `store.save`), and this capture must stay with the one it started with.
    @State private var project: ScanProject
    var onSaved: (ScanProject) -> Void

    init(project: ScanProject, onSaved: @escaping (ScanProject) -> Void) {
        _project = State(initialValue: project)
        self.onSaved = onSaved
        let shots = ProjectStore.folder(for: project.id).appendingPathComponent(ProjectFile.panoShots, isDirectory: true)
        _model = StateObject(wrappedValue: PanoramaCaptureModel(folder: shots))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if building {
                ProcessingView(progress: progress, title: step)
            } else {
                PanoARContainer(arView: model.arView).ignoresSafeArea()
                reticle
                VStack(spacing: 10) {
                    HStack {
                        Button("Cancel") { cancel() }.buttonStyle(.bordered).tint(.white)
                        Spacer()
                        Text("\(model.shotsTaken) of \(model.targets.count)").font(.footnote.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding()
                    HStack(spacing: 8) {
                        Text(message).font(.callout.weight(.semibold)).multilineTextAlignment(.center)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(warning ? AnyShapeStyle(.orange.opacity(0.9)) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
                        PanoGuide.TorchSwitch(model: model)
                    }
                    .padding(.horizontal)
                    HStack { SpotGuide(model: model); Spacer() }.padding(.horizontal)
                    Spacer()
                    Button { finish() } label: {
                        Label(model.allDone ? "Stitch" : "Finish early", systemImage: "checkmark.circle.fill").frame(maxWidth: 220)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(model.shotsTaken < 4)
                    .padding(.bottom, 30)
                }
            }
        }
        .onAppear {
            do { _ = try store.makeFolder(for: project) } catch { model.errorMessage = error.localizedDescription }
            UIApplication.shared.isIdleTimerDisabled = true
            model.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.stop()
        }
        .onChange(of: model.allDone) { _, done in
            // Let the last photo finish saving, then stitch.
            if done { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { finish() } }
        }
        .alert("360 photo", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) { if !building && model.shotsTaken == 0 { cancel() } }
        } message: { Text(model.errorMessage ?? "") }
    }

    private var warning: Bool { model.moved || model.tooFast || PanoGuide.dark(model) }
    private var message: String { PanoGuide.message(model) }
    private var reticle: some View { PanoGuide.Reticle(model: model) }

    private func finish() {
        guard !building, model.shotsTaken >= 4 else { return }
        building = true
        step = String(localized: "Saving the last photo")
        Task { @MainActor in
            // Wait for the last photo to be written.
            for _ in 0..<50 where model.isSaving { try? await Task.sleep(nanoseconds: 100_000_000) }
            model.stop()
            var p = project
            do {
                let report = try await PanoramaBuilder.build(folder: store.folder(for: project), name: project.name) { f, s in
                    Task { @MainActor in progress = f; step = s }
                }
                p.summary = "360° · \(model.savedShots) photos · \(report.width) × \(report.width / 2)"
                store.save(p)
                onSaved(p)
                dismiss()
            } catch {
                building = false
                model.errorMessage = String(localized: "Stitching failed: \(error.localizedDescription). The photos are kept; you can try again from the scan's page.")
                p.summary = "360° · \(model.savedShots) photos · not stitched yet"
                store.save(p)
            }
        }
    }

    private func cancel() {
        model.stop()
        store.delete(project)
        dismiss()
    }
}

/// Stitches a capture's photos into a panorama file. Used after capture, by "Stitch again", and for every
/// stop of a tour.
enum PanoramaBuilder {
    static let listName = "shots.json"

    struct Result {
        var width: Int
        var report: PanoramaStitcher.Report
    }

    /// Output width for single 360 photos: 8192 needs about 1 GB while stitching; phones with less memory get 6144.
    static var fullWidth: Int { ProcessInfo.processInfo.physicalMemory >= 6 << 30 ? 8192 : 6144 }
    /// Tours hold many panoramas and switch between them, so each is a little smaller.
    static var tourWidth: Int { ProcessInfo.processInfo.physicalMemory >= 6 << 30 ? 6144 : 4096 }

    /// A single 360 photo: PanoShots → panorama.jpg, thumbnail and report in the project folder.
    /// `name` is the scan's name, for the floor disc (read from project.json when nil).
    static func build(folder: URL, refine: Bool = true, name: String? = nil,
                      progress: @escaping (Double, String) -> Void) async throws -> Result {
        try await Task.detached(priority: .userInitiated) {
            ProcessingMonitor.begin()
            defer { ProcessingMonitor.end() }
            let (image, result) = try stitch(shots: folder.appendingPathComponent(ProjectFile.panoShots, isDirectory: true),
                                             to: folder.appendingPathComponent(ProjectFile.panorama),
                                             width: fullWidth, centreYaw: nil, refine: refine, label: name, progress: progress)
            writeThumbnail(image, to: folder.appendingPathComponent(ProjectFile.thumbnail))
            let text = "360 photo, stitched \(Date().formatted())\n\(result.report.summary)\n"
            try? text.write(to: folder.appendingPathComponent("processing.txt"), atomically: true, encoding: .utf8)
            return result
        }.value
    }

    /// Settings › 360 photos and tours › Floor: Off, Blur (default) or a disc with the scan's name (plan C2).
    static let floorPatchKey = "panoFloorPatch"
    static var floorPatch: PanoramaStitcher.FloorPatch {
        let raw = UserDefaults.standard.string(forKey: floorPatchKey) ?? PanoramaStitcher.FloorPatch.blur.rawValue
        return PanoramaStitcher.FloorPatch(rawValue: raw) ?? .blur
    }

    /// Stitches the photos in `shots` (with their shots.json) and writes the panorama to `file`. Used for single
    /// 360 photos, every tour stop and retakes, so the settings below apply to all of them. `label` is the scan's
    /// name for the floor disc; when nil it is read from the project.json above `shots`.
    static func stitch(shots: URL, to file: URL, width: Int, centreYaw: Double?, refine: Bool, label: String? = nil,
                       progress: @escaping (Double, String) -> Void) throws -> (CGImage, Result) {
        let data = try Data(contentsOf: shots.appendingPathComponent(listName))
        let capture = try JSONDecoder().decode(PanoCapture.self, from: data)
        var options = PanoramaStitcher.Options()
        options.width = width
        options.refine = refine
        options.centreYaw = centreYaw
        options.fuseDark = PanoramaCaptureModel.brightWindows
        options.floorPatch = floorPatch
        if options.floorPatch == .disc {
            options.floorLabel = labelImage(label ?? projectName(near: shots) ?? "")
        }
        ProcessingMonitor.stage("360: stitching \(capture.shots.count) photos")
        let out = try PanoramaStitcher.stitch(folder: shots, shots: capture.shots, options: options, progress: progress)
        progress(0.98, String(localized: "Saving"))
        try PanoramaStitcher.writeJPEG(out.image, to: file)
        return (out.image, Result(width: width, report: out.report))
    }

    /// The scan's name from the nearest project.json in `folder` or up to three folders above it
    /// (PanoShots, Stops/NN and Stops/NN-retake all sit below the project folder).
    static func projectName(near folder: URL) -> String? {
        var dir = folder
        for _ in 0..<4 {
            let info = dir.appendingPathComponent(ProjectFile.info)
            if let data = try? Data(contentsOf: info), let project = try? JSONDecoder().decode(ScanProject.self, from: data) {
                return project.name
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    /// White text on a clear square, for the floor disc. Nil for an empty name (a plain disc).
    static func labelImage(_ text: String) -> CGImage? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let side: CGFloat = 512
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let image = renderer.image { _ in
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byWordWrapping
            var size: CGFloat = 96
            var attributes: [NSAttributedString.Key: Any] = [:]
            var box = CGRect.zero
            // Shrink the text until it fits the square (at most about three lines).
            while size >= 28 {
                attributes = [.font: UIFont.systemFont(ofSize: size, weight: .semibold),
                              .foregroundColor: UIColor(white: 1, alpha: 0.9),
                              .paragraphStyle: style]
                box = (name as NSString).boundingRect(with: CGSize(width: side, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin], attributes: attributes, context: nil)
                if box.height <= side { break }
                size -= 8
            }
            let height = min(side, ceil(box.height))
            let rect = CGRect(x: 0, y: (side - height) / 2, width: side, height: height)
            (name as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: attributes, context: nil)
        }
        return image.cgImage
    }

    /// The middle of the panorama (90° each way), small.
    static func writeThumbnail(_ image: CGImage, to url: URL) {
        let w = image.width, h = image.height
        guard let crop = image.cropping(to: CGRect(x: w * 3 / 8, y: h / 4, width: w / 4, height: h / 2)) else { return }
        let size = 400
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        ctx.interpolationQuality = .high
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let small = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, small, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        _ = CGImageDestinationFinalize(dest)
    }
}
