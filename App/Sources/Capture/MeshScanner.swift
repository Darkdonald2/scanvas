import ARKit
import RealityKit
import CoreImage
import AVFoundation
import UIKit
import simd

/// Limits for the Space scan's capture warnings ("Move more slowly", "Move closer", "Too close").
/// Settings › Capture warnings turns the banners and the photo skipping off.
enum CaptureWarningLimits {
    /// Turning faster than this (radians a second; 45°/s) shows "Move more slowly".
    static let maxTurnSpeed: Float = 45 * Float.pi / 180
    /// Walking faster than this (metres a second) shows "Move more slowly".
    static let maxWalkSpeed: Float = 0.8
    /// "Move more slowly" clears only once both speeds are below this share of their limits, so it doesn't flicker.
    static let clearFraction: Float = 0.7
    /// Median distance to what the centre of the view sees: beyond this, "Move closer".
    static let maxDistance: Float = 4.0
    /// Nearer than this, "Too close".
    static let minDistance: Float = 0.3
    /// A distance warning clears once the distance is this share back inside the limit (no flicker at the edge).
    static let distanceClearMargin: Float = 0.08
    /// The depth map is read at most this often (seconds), not every frame.
    static let depthCheckInterval: TimeInterval = 0.25
    /// Side of the centre box as a share of the frame's width and height: 0.447² ≈ 20 % of the frame's area.
    static let centreBoxSide: Float = 0.447
    /// The centre box is sampled on this many × this many points (sparse: 144 reads, not 49 152).
    static let depthGrid = 12
    /// Fewer valid depth samples than this: distance unknown, no distance warning.
    static let minDepthSamples = 12
}

/// When recording may start (plan A2, "Keep the first seconds"). Photos taken while ARKit is still settling
/// are in the wrong place and are later dropped by alignment, so on-phone keyframes (and raw frames) wait until
/// tracking has been normal for a moment, the mesh has started and the camera has stopped adjusting exposure.
enum CaptureStartLimits {
    /// Tracking must have been `.normal` this long without a break (seconds), at the start and after every interruption.
    static let trackingHold: TimeInterval = 1.5
    /// The live mesh must have at least this many vertices (counted in the half-second stats pass).
    static let minVertices = 300
    /// After the tracking hold, wait at most this long (seconds) for exposure and white balance to stop adjusting,
    /// so a flickering light can never block the scan.
    static let exposureCap: TimeInterval = 2.0
    /// The camera's exposure state is read at most this often (seconds), not every frame.
    static let exposureCheckInterval: TimeInterval = 0.25
    /// Safety net: if the hold has not been met this long (seconds) after it began, record anyway whenever
    /// tracking is normal, so the user is never stuck. Raw capture uses the same value.
    static let safetyNet: TimeInterval = 6.0
    /// Raw photos start this long after the exposure lock is requested (i.e. after the tracking hold).
    static let rawAfterLock: TimeInterval = 0.5
}

/// One capture warning, shown as a single banner on the Space scan screen.
enum CaptureWarning: Equatable {
    case tooFast, tooFar, tooClose
    /// Plan E3: the light estimate is low (`LowLightGate`). Lowest priority.
    case tooDark

    var message: String {
        switch self {
        case .tooFast: return String(localized: "Move more slowly")
        case .tooFar: return String(localized: "Move closer")
        case .tooClose: return String(localized: "Too close")
        case .tooDark: return String(localized: "Too dark for good photos")
        }
    }

    var symbol: String {
        switch self {
        case .tooFast: return "tortoise.fill"
        case .tooFar: return "figure.walk"
        case .tooClose: return "hand.raised.fill"
        case .tooDark: return "moon.fill"
        }
    }
}

/// A downscaled camera image plus depth, kept during a scan so the mesh can be coloured afterwards.
struct Keyframe {
    static let width = 256, height = 192
    var rgb: [UInt8]              // width × height × 3
    var depth: [Float16]          // width × height, metres (empty if unavailable); half precision keeps long scans in memory
    var worldToCamera: simd_float4x4
    var cameraPosition: SIMD3<Float>
    var fx: Float, fy: Float, cx: Float, cy: Float
    /// Index of the sharp photo saved for this keyframe (`photo_<n>.jpg`), or −1.
    var photo = -1
    /// Mesh-anchor transforms when the photo was taken, to undo ARKit drift corrections later.
    var anchorTransforms: [UUID: simd_float4x4] = [:]
    /// Image sharpness (variance of the Laplacian); low means motion blur.
    var sharpness: Float = 1

    /// Photos are full camera resolution unless turned off in Settings (1600×1200 then).
    static var fullResolution: Bool { UserDefaults.standard.object(forKey: "fullResPhotos") as? Bool ?? true }
    static var photoWidth: Int { widthOfPhoto(full: fullResolution) }
    static var photoHeight: Int { heightOfPhoto(full: fullResolution) }
    /// Photo size for a given full-resolution setting (plan E2: a resumed run uses the setting the scan was taken with).
    static func widthOfPhoto(full: Bool) -> Int { full ? 1920 : 1600 }
    static func heightOfPhoto(full: Bool) -> Int { full ? 1440 : 1200 }
    static func photoName(_ n: Int) -> String { "photo_\(n).jpg" }
}

/// Large-space LiDAR scanning: ARKit scene reconstruction with live mesh, keyframes for colour.
final class MeshScanner: NSObject, ObservableObject, ARSessionDelegate {
    @Published var triangleCount = 0
    @Published var trackingMessage: String?
    @Published var isScanning = false
    @Published var keyframeCount = 0
    @Published var elapsed: TimeInterval = 0
    /// True while the phone moves or turns too fast for sharp photos.
    @Published var tooFast = false

    let arView: ARView
    var captureColour = true
    var maxKeyframes = 700
    /// Raw capture for computer processing (nil when off).
    var raw: RawRecorder?
    @Published var rawFrames = 0
    /// What raw capture is doing, for the scan screens to show. Without raw capture (photo textures on) it
    /// shows the on-phone keyframe photos instead, so one badge covers both (plan A2).
    enum RawState { case off, gettingReady, recording, paused }
    @Published var rawState: RawState = .off
    private var rawStateNow: RawState = .off
    private var rawWaitSince: TimeInterval?
    private var rawForced = false
    @Published var rawBytes: Int64 = 0

    private var keyframes: [Keyframe] = []
    private var lastKeyTransform: simd_float4x4?
    private var lastKeyTime: TimeInterval = 0
    private var lastStatsTime: TimeInterval = 0
    private var startTime = Date()
    private let lock = NSLock()
    /// Where sharp photos are written while scanning (nil = colour only).
    var photoDirectory: URL?
    private var photoCount = 0
    /// Lock exposure and white balance once tracking settles, so every photo has the same brightness and colour.
    var lockExposure = true
    /// Called on the main thread for every camera frame (pipe tracing uses it to aim).
    var frameHandler: ((ARFrame) -> Void)?
    /// Detect horizontal planes so the floor and ceiling heights are known while scanning.
    var detectPlanes = false
    /// ARKit Y of the lowest floor plane and the ceiling plane seen so far.
    @Published var floorEstimate: Float?
    @Published var ceilingEstimate: Float?
    var showMesh = true {
        didSet { applyDebugOptions() }
    }
    /// True while the coverage view (plan A4) is showing colours: RealityKit's own wireframe is hidden then, because
    /// its colours fight with green and amber. With the overlay off the wireframe follows `showMesh` as before.
    private var wireframeHiddenByOverlay = false
    private func applyDebugOptions() {
        let wireframe = showMesh && !wireframeHiddenByOverlay
        arView.debugOptions = wireframe ? [.showSceneUnderstanding] : []
    }
    private var exposureLocked = false
    private var normalSince: TimeInterval?
    /// Every mesh anchor seen so far. Kept here so the scan survives the app being paused
    /// (screenshot, notification, app switcher), when ARKit can drop anchors from the session.
    private var meshAnchors: [UUID: ARMeshAnchor] = [:]
    private let anchorLock = NSLock()
    /// Anchors dropped on the camera's path during raw capture. ARKit moves them when it corrects its map, so
    /// the computer can work out afterwards how far each early photo's position has shifted.
    private var poseAnchors: [UUID: simd_float4x4] = [:]
    private var lastPoseAnchor: (transform: simd_float4x4, time: TimeInterval)?
    static let poseAnchorName = "scanvas-pose"
    private var sharpnessMean: Float = 0
    private var motionPose: simd_float4x4?
    private var motionTime: TimeInterval = 0
    private var linearSpeed: Float = 0, angularSpeed: Float = 0
    private var fastSince: TimeInterval?, slowSince: TimeInterval?
    /// Capture warnings (Settings › Capture warnings). Space scans set this; Pipes leave it off.
    var captureWarnings = false
    /// The capture warning to show (nil = none). Tracking messages come from `trackingMessage` and take priority.
    @Published var captureWarning: CaptureWarning?
    private var warningNow: CaptureWarning?
    private var movingTooFast = false
    private var distanceWarning: CaptureWarning?
    private var lastDepthCheck: TimeInterval = 0
    /// Plan E3: low light (read twice a second, with the other capture warnings) and the torch.
    private var lowLight = LowLightGate()
    @Published private(set) var torchOn = false
    /// Torch switched while exposure was locked: exposure is unlocked so the camera can adjust to the new light,
    /// and locked again `torchRelockDelay` seconds later (frame time, set on the first frame after the switch).
    private var torchRelockPending = false
    private var torchRelockAt: TimeInterval?
    static let torchRelockDelay: TimeInterval = 1.5
    /// Keyframe photos not saved because "Move more slowly" was showing (they would be blurred).
    private(set) var photosSkippedTooFast = 0
    /// How well the saved photos cover the surface (plan A3), fed on the delegate (main) queue for every keyframe
    /// whose photo is saved, or, with raw capture on, for every raw frame the recorder keeps (plan A4). The coverage
    /// view (A4) draws it; the finish check (A5) reads it.
    let coverage = Coverage()
    /// Photos added to `coverage` this scan (keyframe photos or raw frames).
    private(set) var coverageFeeds = 0
    /// The coverage view over the live mesh (plan A4). Nil unless the Space scan screen turns it on: Pipes never
    /// do. Created, used and removed on the main queue.
    private(set) var coverageOverlay: CoverageOverlay?
    /// The overlay's line for processing.txt, kept when the scan stops (nil if there was no overlay).
    private(set) var coverageOverlaySummary: String?
    /// What the finish check (plan A5) found, added to the "coverage:" line of processing.txt. Set on the main
    /// queue before `stop()`; nil when the check did not run.
    var finishCheckNote: String?
    // Start hold (plan A2). All of this is read and written on the ARSession delegate queue, which is the main
    // queue here (no `delegateQueue` is set); SpaceProcessing reads `startHoldSummary` after `stop()`.
    /// Mesh vertices, counted in the half-second stats pass.
    private var meshVertexCount = 0
    /// Exposure wait: when it began (tracking hold met), whether it is over, how long it took and why it ended.
    private var exposureWaitStart: TimeInterval?
    private var exposureDone = false
    private var exposureWaitTook: TimeInterval = 0
    private var exposureOutcome = "not reached"
    private var lastExposureCheck: TimeInterval = 0
    /// When the exposure wait ended. The exposure lock is applied then, not before, so it never freezes the
    /// camera half way through measuring the light.
    private var exposureReadyAt: TimeInterval?
    /// Keyframe hold: when the current hold began, whether its safety net has fired, and whether keyframes
    /// were allowed on the previous frame.
    private var keyWaitSince: TimeInterval?
    private var keyForced = false
    private var keysWereAllowed = false
    private var keyframesStarted = false
    private var firstFrameTime: TimeInterval?
    private var keyframesStartedAfter: TimeInterval?
    /// Camera frames with normal tracking that would have been keyframe candidates but were held back.
    private var heldAtStart = 0
    private var heldAfterInterruptions = 0
    private var interruptions = 0
    private var safetyNetUsed = false
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let photoQueue = DispatchQueue(label: "scanvas.photos", qos: .utility)
    private let pendingPhotos = DispatchSemaphore(value: 3)

    static var isSupported: Bool { ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) }

    override init() {
        arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        super.init()
        arView.session.delegate = self
        arView.renderOptions = [.disableMotionBlur, .disableDepthOfField, .disablePersonOcclusion, .disableGroundingShadows]
        arView.environment.sceneUnderstanding.options = []
        arView.debugOptions = [.showSceneUnderstanding]
    }

    func start() {
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else {
            config.sceneReconstruction = .mesh
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        if detectPlanes {
            config.planeDetection = [.horizontal]
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
                config.frameSemantics.insert(.smoothedSceneDepth)
            }
        }
        config.environmentTexturing = .none
        config.worldAlignment = .gravity
        // Raw capture at 4K: sharper photos for computer processing, where the device supports it.
        if raw != nil && RawRecorder.use4K, let format = ARWorldTrackingConfiguration.recommendedVideoFormatFor4KResolution {
            config.videoFormat = format
        }
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        anchorLock.lock(); poseAnchors = [:]; anchorLock.unlock()
        lastPoseAnchor = nil
        normalSince = nil
        rawWaitSince = nil
        rawForced = false
        rawStateNow = .off
        rawState = .off
        movingTooFast = false
        distanceWarning = nil
        warningNow = nil
        captureWarning = nil
        lastDepthCheck = 0
        lowLight.reset()
        torchRelockPending = false
        torchRelockAt = nil
        photosSkippedTooFast = 0
        coverage.reset()
        coverageFeeds = 0
        resetStartHold()
        startTime = Date()
        isScanning = true
    }

    func stop() {
        isScanning = false
        if let overlay = coverageOverlay {
            coverageOverlaySummary = overlay.summary
            overlay.removeAll()
            coverageOverlay = nil
        }
        setTorch(false)
        setExposureLock(false)
        arView.session.pause()
    }

    /// Plan E3. Main thread. If exposure is already locked, it is unlocked so the camera can measure the new
    /// light, and locked again after `torchRelockDelay` (see `torchRelockReady`).
    func setTorch(_ on: Bool) {
        guard on != torchOn, Torch.set(on) else { return }
        torchOn = on
        guard isScanning, exposureLocked else { return }
        setExposureLock(false)
        torchRelockPending = true
        torchRelockAt = nil
    }

    /// False while waiting to lock exposure again after the torch was switched. Delegate (main) queue.
    private func torchRelockReady(_ now: TimeInterval) -> Bool {
        guard torchRelockPending else { return true }
        guard let at = torchRelockAt else {
            torchRelockAt = now + Self.torchRelockDelay
            return false
        }
        guard now >= at else { return false }
        torchRelockPending = false
        torchRelockAt = nil
        return true
    }

    private func setExposureLock(_ on: Bool) {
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

    // MARK: Coverage view (plan A4)

    /// Creates the coverage view. Main queue; call before `start()`. Space scans only.
    func enableCoverageOverlay() {
        guard coverageOverlay == nil else { return }
        let overlay = CoverageOverlay(arView: arView, coverage: coverage)
        overlay.onHideWireframe = { [weak self] hide in
            guard let self, hide != self.wireframeHiddenByOverlay else { return }
            self.wireframeHiddenByOverlay = hide
            self.applyDebugOptions()
        }
        coverageOverlay = overlay
    }

    /// One line for processing.txt: how many photos fed the coverage model and how big it got.
    var coverageSummary: String {
        let source = raw != nil ? "raw frames" : "keyframe photos"
        var s = "coverage: \(coverageFeeds) \(source) added, \(coverage.cellCount) cells"
        if let note = finishCheckNote { s += "; " + note }
        return s
    }

    // MARK: Start hold (plan A2)

    private func resetStartHold() {
        meshVertexCount = 0
        exposureWaitStart = nil
        exposureDone = false
        exposureWaitTook = 0
        exposureOutcome = "not reached"
        lastExposureCheck = 0
        exposureReadyAt = nil
        keyWaitSince = nil
        keyForced = false
        keysWereAllowed = false
        keyframesStarted = false
        firstFrameTime = nil
        keyframesStartedAfter = nil
        heldAtStart = 0
        heldAfterInterruptions = 0
        interruptions = 0
        safetyNetUsed = false
    }

    /// Tracking has been normal for the hold, the mesh has started and exposure has settled (or its cap passed).
    private func startConditionsMet(_ now: TimeInterval, steady: TimeInterval) -> Bool {
        guard steady > CaptureStartLimits.trackingHold else { return false }
        let exposureOK = exposureSettled(now)
        let meshOK = meshVertexCount >= CaptureStartLimits.minVertices
        return exposureOK && meshOK
    }

    /// The exposure wait starts when the tracking hold is first met. The exposure lock is requested when the
    /// wait ends, so the camera finishes measuring the light first. It ends when the camera reports it is adjusting neither exposure nor white balance, or after
    /// `exposureCap` seconds. It happens once per scan: after an interruption the lock (or the settled camera)
    /// is still in place, so only the tracking hold applies again.
    private func exposureSettled(_ now: TimeInterval) -> Bool {
        if exposureDone { return true }
        if exposureWaitStart == nil { exposureWaitStart = now }
        let started = exposureWaitStart ?? now
        let waited = now - started
        if waited >= CaptureStartLimits.exposureCap {
            endExposureWait(waited, "gave up at the \(Int(CaptureStartLimits.exposureCap)) s cap")
            return true
        }
        // The device's state is read only a few times a second.
        guard now - lastExposureCheck >= CaptureStartLimits.exposureCheckInterval else { return false }
        lastExposureCheck = now
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera else {
            endExposureWait(waited, "camera state not readable")
            return true
        }
        let adjusting = device.isAdjustingExposure || device.isAdjustingWhiteBalance
        if adjusting { return false }
        endExposureWait(waited, "settled")
        return true
    }

    private func endExposureWait(_ waited: TimeInterval, _ outcome: String) {
        exposureDone = true
        exposureWaitTook = waited
        exposureOutcome = outcome
        exposureReadyAt = (exposureWaitStart ?? 0) + waited
    }

    /// Whether on-phone keyframes may be recorded on this frame. Same shape as raw capture's rule: wait for the
    /// hold, but if it has not been met within `safetyNet` seconds of the hold starting, record whenever
    /// tracking is normal until it is met.
    private func keyframeGate(_ now: TimeInterval, ready: Bool, normal: Bool) -> Bool {
        var allowed = ready
        if ready {
            keyForced = false
            keyWaitSince = nil
        } else {
            if keyWaitSince == nil { keyWaitSince = now }
            let waited = now - (keyWaitSince ?? now)
            if waited > CaptureStartLimits.safetyNet && !keyForced {
                keyForced = true
                safetyNetUsed = true
            }
            allowed = keyForced && normal
        }
        noteHold(now, allowed: allowed, normal: normal)
        return allowed
    }

    /// Counts what the hold kept back, for processing.txt.
    private func noteHold(_ now: TimeInterval, allowed: Bool, normal: Bool) {
        if allowed {
            if !keyframesStarted {
                keyframesStarted = true
                let first = firstFrameTime ?? now
                keyframesStartedAfter = now - first
            }
        } else if normal && captureColour {
            // Only frames the keyframe path would have looked at before A2 (tracking normal, photos on).
            if keyframesStarted {
                heldAfterInterruptions += 1
            } else {
                heldAtStart += 1
            }
        }
        if keysWereAllowed && !allowed { interruptions += 1 }
        keysWereAllowed = allowed
    }

    /// The badge's state, published only when it changes.
    private func publishStartState(_ state: RawState) {
        guard state != rawStateNow else { return }
        rawStateNow = state
        DispatchQueue.main.async { self.rawState = state }
    }

    /// One line for processing.txt: what the start hold kept back and how long the exposure wait took.
    var startHoldSummary: String {
        var s = "start hold: \(heldAtStart) camera frames held back at the start"
        if let after = keyframesStartedAfter {
            s += " (keyframes began \(String(format: "%.1f", after)) s after the first frame)"
        } else {
            s += " (keyframes never began)"
        }
        s += ", \(heldAfterInterruptions) held back after \(interruptions) interruptions"
        let wait = String(format: "%.2f", exposureWaitTook)
        s += "; exposure wait \(wait) s (\(exposureOutcome), lock \(lockExposure ? "on" : "off"))"
        s += "; safety net used \(safetyNetUsed ? "yes" : "no")"
        return s
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { remember(anchors) }
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { remember(anchors) }
    /// The scan keeps removed mesh anchors (see `meshAnchors`); only the coverage view drops their overlay.
    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) { coverageOverlay?.remove(anchors) }

    private func remember(_ anchors: [ARAnchor]) {
        guard isScanning else { return }
        anchorLock.lock()
        for case let a as ARMeshAnchor in anchors { meshAnchors[a.identifier] = a }
        for a in anchors where a.name == Self.poseAnchorName { poseAnchors[a.identifier] = a.transform }
        anchorLock.unlock()
        coverageOverlay?.update(anchors)
        guard detectPlanes else { return }
        var floor = floorEstimate, ceiling = ceilingEstimate
        for case let p as ARPlaneAnchor in anchors where p.planeExtent.width * p.planeExtent.height > 0.5 {
            let y = (p.transform * SIMD4(p.center, 1)).y
            switch p.classification {
            case .floor: floor = min(floor ?? y, y)
            case .ceiling: ceiling = max(ceiling ?? y, y)
            default: break
            }
        }
        if floor != floorEstimate { floorEstimate = floor }
        if ceiling != ceilingEstimate { ceilingEstimate = ceiling }
    }

    /// Smoothed walking and turning speed; flags "too fast" after it lasts a moment, clears after it calms down.
    private func trackSpeed(_ t: simd_float4x4, _ now: TimeInterval) {
        defer { motionPose = t; motionTime = now }
        guard isScanning, let last = motionPose, now > motionTime else { return }
        let dt = Float(now - motionTime)
        let moved = simd_distance(SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z), SIMD3(last.columns.3.x, last.columns.3.y, last.columns.3.z))
        let f0 = SIMD3(last.columns.2.x, last.columns.2.y, last.columns.2.z), f1 = SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        let turned = acos(min(1, max(-1, simd_dot(f0, f1))))
        linearSpeed = linearSpeed * 0.85 + (moved / dt) * 0.15
        angularSpeed = angularSpeed * 0.85 + (turned / dt) * 0.15
        let fast = linearSpeed > 0.55 || angularSpeed > 0.9      // ~0.55 m/s or ~50°/s
        if fast { slowSince = nil; if fastSince == nil { fastSince = now } } else { fastSince = nil; if slowSince == nil { slowSince = now } }
        let warn: Bool
        if tooFast { warn = !(slowSince.map { now - $0 > 0.6 } ?? false) } else { warn = fastSince.map { now - $0 > 0.25 } ?? false }
        if warn != tooFast { DispatchQueue.main.async { self.tooFast = warn } }
    }

    /// Capture warnings: "Move more slowly" from the smoothed speeds (with hysteresis), and the distance to
    /// what the centre of the view sees, read from the depth map a few times a second.
    private func updateWarnings(_ frame: ARFrame, _ now: TimeInterval) {
        guard isScanning, captureWarnings else { return }
        updateTooFast()
        if now - lastDepthCheck >= CaptureWarningLimits.depthCheckInterval {
            lastDepthCheck = now
            updateDistance(frame)
        }
        let intensity: Double? = frame.lightEstimate.map { Double($0.ambientIntensity) }
        _ = lowLight.update(intensity, at: now)
        let dark: CaptureWarning? = lowLight.dark ? .tooDark : nil
        let warning: CaptureWarning? = movingTooFast ? .tooFast : (distanceWarning ?? dark)
        if warning != warningNow {
            warningNow = warning
            DispatchQueue.main.async { self.captureWarning = warning }
        }
    }

    private func updateTooFast() {
        let turnLimit = CaptureWarningLimits.maxTurnSpeed
        let walkLimit = CaptureWarningLimits.maxWalkSpeed
        if movingTooFast {
            let k = CaptureWarningLimits.clearFraction
            let calmTurn = angularSpeed < turnLimit * k
            let calmWalk = linearSpeed < walkLimit * k
            if calmTurn && calmWalk { movingTooFast = false }
        } else {
            let turning = angularSpeed > turnLimit
            let walking = linearSpeed > walkLimit
            if turning || walking { movingTooFast = true }
        }
    }

    private func updateDistance(_ frame: ARFrame) {
        guard let d = Self.centreDepth(frame) else {
            distanceWarning = nil
            return
        }
        let far = CaptureWarningLimits.maxDistance
        let near = CaptureWarningLimits.minDistance
        let margin = CaptureWarningLimits.distanceClearMargin
        if distanceWarning == .tooFar {
            let clearBelow: Float = far * (1 - margin)
            if d < clearBelow { distanceWarning = nil }
        } else if distanceWarning == .tooClose {
            let clearAbove: Float = near * (1 + margin)
            if d > clearAbove { distanceWarning = nil }
        }
        if distanceWarning == nil {
            if d > far {
                distanceWarning = .tooFar
            } else if d < near {
                distanceWarning = .tooClose
            }
        }
    }

    /// Median LiDAR depth (metres) in the centre box of the frame, from a sparse grid of samples; nil if unknown.
    static func centreDepth(_ frame: ARFrame) -> Float? {
        guard let map = frame.sceneDepth?.depthMap ?? frame.smoothedSceneDepth?.depthMap else { return nil }
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map)
        let h = CVPixelBufferGetHeight(map)
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        let side = CaptureWarningLimits.centreBoxSide
        let boxW = max(1, Int(Float(w) * side))
        let boxH = max(1, Int(Float(h) * side))
        let x0 = (w - boxW) / 2
        let y0 = (h - boxH) / 2
        let n = CaptureWarningLimits.depthGrid
        var samples: [Float] = []
        samples.reserveCapacity(n * n)
        for j in 0..<n {
            let dy = (j * boxH + boxH / 2) / n
            let y = min(h - 1, y0 + dy)
            let row = (base + y * rowBytes).assumingMemoryBound(to: Float32.self)
            for i in 0..<n {
                let dx = (i * boxW + boxW / 2) / n
                let x = min(w - 1, x0 + dx)
                let v: Float = row[x]
                if v.isFinite && v > 0 { samples.append(v) }
            }
        }
        guard samples.count >= CaptureWarningLimits.minDepthSamples else { return nil }
        samples.sort()
        return samples[samples.count / 2]
    }

    /// Ask ARKit to find its old position after an interruption, so new mesh lines up with the old.
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let now = frame.timestamp
        frameHandler?(frame)
        trackSpeed(frame.camera.transform, now)
        updateWarnings(frame, now)
        if isScanning, let overlay = coverageOverlay {
            let c = frame.camera.transform.columns.3
            overlay.tick(cameraPosition: SIMD3<Float>(c.x, c.y, c.z))
        }
        // How long tracking has been steady. Photos taken while ARKit is still finding its feet (the first second
        // or two, and just after it loses and regains its place) are in the wrong spot, so nothing is recorded then.
        if case .normal = frame.camera.trackingState {
            if normalSince == nil { normalSince = now }
        } else {
            normalSince = nil
        }
        let steady = normalSince.map { now - $0 } ?? 0
        let normal = normalSince != nil
        let hold = CaptureStartLimits.trackingHold
        if isScanning && firstFrameTime == nil { firstFrameTime = now }
        // Plan A2: tracking held, mesh started, exposure settled (or its 2 s cap reached).
        let startReady = isScanning && startConditionsMet(now, steady: steady)
        // Lock exposure only once the camera has stopped adjusting (or the cap passed), never mid-measurement.
        if lockExposure && !exposureLocked && isScanning && exposureDone && torchRelockReady(now) { setExposureLock(true) }
        let sinceExposure: TimeInterval = exposureReadyAt.map { now - $0 } ?? 0
        // Raw photos start half a second after the exposure lock, so every one has the same brightness,
        // and also wait for the mesh and exposure conditions above (never earlier than before A2).
        if isScanning, let raw {
            let rawSteady = steady > hold + CaptureStartLimits.rawAfterLock
            let lockSettled = sinceExposure > CaptureStartLimits.rawAfterLock
            var record = rawSteady && startReady && lockSettled
            if record {
                rawForced = false
                rawWaitSince = nil
            } else {
                // Safety net: never keep the user waiting. If tracking hasn't settled within 6 seconds (it can
                // flicker in dim or plain rooms), record anyway whenever tracking is normal, until it does settle.
                if rawWaitSince == nil { rawWaitSince = now }
                if now - (rawWaitSince ?? now) > CaptureStartLimits.safetyNet { rawForced = true }
                record = rawForced && normalSince != nil
            }
            if record {
                dropPoseAnchor(frame, now)
                let before = raw.frameCount
                raw.consider(frame, turning: angularSpeed, walking: linearSpeed,
                             anchors: { nearbyAnchors(frame.camera.transform) },
                             poseAnchors: { nearbyPoseAnchors(frame.camera.transform) })
                // Plan A4: raw frames are the photos Studio textures from, so they feed the coverage model.
                if raw.frameCount > before { addRawCoverage(frame) }
            }
            let state: RawState = record ? .recording : (raw.frameCount == 0 ? .gettingReady : .paused)
            publishStartState(state)
        }
        // On-phone keyframes: the same hold, with their own 6 s safety net.
        let keysAllowed = isScanning && keyframeGate(now, ready: startReady, normal: normal)
        if isScanning && raw == nil && captureColour {
            // Without raw capture the same badge shows the keyframe photos' state.
            let waiting: RawState = keyframesStarted ? .paused : .gettingReady
            publishStartState(keysAllowed ? .recording : waiting)
        }
        if now - lastStatsTime > 0.5 {
            lastStatsTime = now
            anchorLock.lock()
            let tris = meshAnchors.values.reduce(0) { $0 + $1.geometry.faces.count }
            let verts = meshAnchors.values.reduce(0) { $0 + $1.geometry.vertices.count }
            anchorLock.unlock()
            meshVertexCount = verts
            let message = Self.message(for: frame.camera.trackingState)
            let kf = keyframes.count
            let rf = raw?.frameCount ?? 0, rb = raw?.bytes ?? 0
            DispatchQueue.main.async {
                self.rawFrames = rf
                self.rawBytes = rb
                self.triangleCount = tris
                self.trackingMessage = message
                self.keyframeCount = kf
                self.elapsed = Date().timeIntervalSince(self.startTime)
            }
        }
        guard isScanning, captureColour, case .normal = frame.camera.trackingState else { return }
        // Plan A2: nothing is recorded while the start hold (or the hold after an interruption) is on.
        guard keysAllowed else { return }
        let t = frame.camera.transform
        if let last = lastKeyTransform {
            let moved = simd_distance(SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z),
                                      SIMD3(last.columns.3.x, last.columns.3.y, last.columns.3.z))
            let turned = acos(min(1, max(-1, simd_dot(SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z),
                                                       SIMD3(last.columns.2.x, last.columns.2.y, last.columns.2.z)))))
            guard now - lastKeyTime > 0.2, moved > 0.1 || turned > 0.1 else { return }
        }
        guard var kf = Self.makeKeyframe(frame) else { return }
        kf.anchorTransforms = nearbyAnchors(t)
        // Skip motion-blurred frames unless it has been a while since the last photo.
        if sharpnessMean > 0 && kf.sharpness < sharpnessMean * 0.6 && now - lastKeyTime < 1.5 { return }
        sharpnessMean = sharpnessMean == 0 ? kf.sharpness : sharpnessMean * 0.9 + kf.sharpness * 0.1
        lastKeyTransform = t
        lastKeyTime = now
        // Capture warnings: while "Move more slowly" shows, the sharp photo would be smeared, so it is not saved.
        // The small keyframe is still kept (vertex colour, camera path). Raw capture is not affected.
        let skipPhoto = captureWarnings && movingTooFast
        do {
            if skipPhoto && photoDirectory != nil {
                photosSkippedTooFast += 1
            } else if let dir = photoDirectory, pendingPhotos.wait(timeout: .now()) == .success {
                // Each waiting photo is an 11 MB image, so never let more than a few queue up behind the encoder.
                if let cg = photo(from: frame) {
                    kf.photo = photoCount
                    let url = dir.appendingPathComponent(Keyframe.photoName(photoCount))
                    photoCount += 1
                    let pending = pendingPhotos
                    photoQueue.async {
                        autoreleasepool {
                            try? UIImage(cgImage: cg).jpegData(compressionQuality: 0.88)?.write(to: url)
                        }
                        pending.signal()
                    }
                } else {
                    pendingPhotos.signal()
                }
            }
            if kf.photo >= 0 { addCoverage(kf, t) }
            lock.lock()
            keyframes.append(kf)
            if keyframes.count > maxKeyframes {
                // Long scans: drop the photo that adds least, i.e. the blurrier of the two most similar views,
                // so coverage of the whole space stays even instead of thinning out the start of the scan.
                keyframes.remove(at: Self.mostRedundant(keyframes))
            }
            lock.unlock()
        }
    }

    /// Plan A3: a sparse sample of this keyframe's down-sampled depth (about 3 000 points, unprojected the way the
    /// camera refiner does) goes into the coverage model. Runs on the delegate (main) queue.
    private func addCoverage(_ kf: Keyframe, _ t: simd_float4x4) {
        let s = Coverage.depthSamples(depth: kf.depth, width: Keyframe.width, height: Keyframe.height,
                                      fx: kf.fx, fy: kf.fy, cx: kf.cx, cy: kf.cy, cameraToWorld: t)
        let sharp = kf.sharpness >= sharpnessMean * CoverageLimits.sharpFraction
        coverage.add(points: s.points, normals: s.normals, camera: kf.cameraPosition, sharp: sharp)
        coverageFeeds += 1
    }

    /// Plan A4: with raw capture on the phone saves no keyframe photos (`photoDirectory` is nil), so the coverage
    /// model is fed from each frame the raw recorder actually kept instead: those are the photos Studio textures
    /// from, so "green" still means "a photo that will be used for texturing saw this well". Same sampling as
    /// `addCoverage`, from the frame's own 256×192 LiDAR depth. Intrinsics are scaled to the depth map by the width
    /// ratio, as Studio does with the same files. There is no Laplacian sharpness for raw frames (computing it
    /// would mean reading the full-size image), so "sharp" uses the capture warning speed limits instead.
    /// Runs on the delegate (main) queue, about 6 times a second.
    private func addRawCoverage(_ frame: ARFrame) {
        guard let map = frame.sceneDepth?.depthMap,
              CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32 else { return }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return }
        let w = CVPixelBufferGetWidth(map)
        let h = CVPixelBufferGetHeight(map)
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        let imageWidth = CVPixelBufferGetWidthOfPlane(frame.capturedImage, 0)
        guard w > 0, h > 0, imageWidth > 0 else { return }
        var depth = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = (base + y * rowBytes).assumingMemoryBound(to: Float32.self)
            for x in 0..<w { depth[y * w + x] = row[x] }
        }
        let scale: Float = Float(w) / Float(imageWidth)
        let k = frame.camera.intrinsics
        let fx: Float = k[0][0] * scale
        let fy: Float = k[1][1] * scale
        let cx: Float = k[2][0] * scale
        let cy: Float = k[2][1] * scale
        let t = frame.camera.transform
        let s = Coverage.depthSamples(depth: depth, width: w, height: h, fx: fx, fy: fy, cx: cx, cy: cy, cameraToWorld: t)
        let calmTurn = angularSpeed <= CaptureWarningLimits.maxTurnSpeed
        let calmWalk = linearSpeed <= CaptureWarningLimits.maxWalkSpeed
        let camera = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        coverage.add(points: s.points, normals: s.normals, camera: camera, sharp: calmTurn && calmWalk)
        coverageFeeds += 1
    }

    /// The anchors around what the camera looks at: enough to correct drift later. (Keeping every anchor for
    /// every photo grows into hundreds of megabytes on long scans.)
    func nearbyAnchors(_ t: simd_float4x4) -> [UUID: simd_float4x4] {
        let look = SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z) - SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z) * 1.5
        anchorLock.lock()
        let near = meshAnchors.values.sorted {
            simd_distance_squared(SIMD3($0.transform.columns.3.x, $0.transform.columns.3.y, $0.transform.columns.3.z), look)
                < simd_distance_squared(SIMD3($1.transform.columns.3.x, $1.transform.columns.3.y, $1.transform.columns.3.z), look)
        }.prefix(8)
        anchorLock.unlock()
        return Dictionary(uniqueKeysWithValues: near.map { ($0.identifier, $0.transform) })
    }

    /// Leaves an anchor where the camera is now, whenever it has moved on from the last one.
    private func dropPoseAnchor(_ frame: ARFrame, _ now: TimeInterval) {
        let t = frame.camera.transform
        if let last = lastPoseAnchor {
            let moved = simd_distance(SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z),
                                      SIMD3(last.transform.columns.3.x, last.transform.columns.3.y, last.transform.columns.3.z))
            let turned = acos(min(1, max(-1, simd_dot(SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z),
                                                       SIMD3(last.transform.columns.2.x, last.transform.columns.2.y, last.transform.columns.2.z)))))
            let since = now - last.time
            guard since > 3 || (since > 0.7 && (moved > 0.5 || turned > 0.6)) else { return }
        }
        let anchor = ARAnchor(name: Self.poseAnchorName, transform: t)
        arView.session.add(anchor: anchor)
        anchorLock.lock(); poseAnchors[anchor.identifier] = t; anchorLock.unlock()
        lastPoseAnchor = (t, now)
    }

    /// The three path anchors nearest the camera, as they are placed right now.
    func nearbyPoseAnchors(_ t: simd_float4x4) -> [UUID: simd_float4x4] {
        let here = SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        anchorLock.lock()
        let near = poseAnchors.sorted {
            simd_distance_squared(SIMD3($0.value.columns.3.x, $0.value.columns.3.y, $0.value.columns.3.z), here)
                < simd_distance_squared(SIMD3($1.value.columns.3.x, $1.value.columns.3.y, $1.value.columns.3.z), here)
        }.prefix(3)
        anchorLock.unlock()
        return Dictionary(uniqueKeysWithValues: near.map { ($0.key, $0.value) })
    }

    /// Every path anchor's current pose.
    func poseAnchorTransforms() -> [UUID: simd_float4x4] {
        anchorLock.lock(); defer { anchorLock.unlock() }
        return poseAnchors
    }

    /// Every mesh anchor's current pose.
    func anchorTransforms() -> [UUID: simd_float4x4] {
        anchorLock.lock(); defer { anchorLock.unlock() }
        return meshAnchors.mapValues { $0.transform }
    }

    /// The camera image at full resolution (same framing as the keyframe).
    private func photo(from frame: ARFrame) -> CGImage? {
        let image = CIImage(cvPixelBuffer: frame.capturedImage)
        let sx = CGFloat(Keyframe.photoWidth) / image.extent.width, sy = CGFloat(Keyframe.photoHeight) / image.extent.height
        let scaled = image.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        return ciContext.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: Keyframe.photoWidth, height: Keyframe.photoHeight))
    }

    /// Plan E2: waits for pending photo writes and returns every keyframe, drift-corrected. After `stop()` the
    /// mesh anchors no longer change, so this is the same list `correctedKeyframes()` and `photoKeyframes()` give
    /// later; processing takes it once, at Finish, and no longer needs the scanner afterwards.
    func finishedKeyframes() -> [Keyframe] {
        photoQueue.sync {}
        return correctedKeyframes()
    }

    /// Waits for pending photo writes and returns the keyframes that have photos, drift-corrected.
    func photoKeyframes() -> [Keyframe] {
        photoQueue.sync {}
        return correctedKeyframes().filter { $0.photo >= 0 }
    }

    /// ARKit keeps refining where mesh anchors sit as it learns the space. Photos taken early were placed
    /// against the old positions, so move each photo's camera by how much the anchor it was looking at moved since.
    func correctedKeyframes() -> [Keyframe] {
        lock.lock(); let frames = keyframes; lock.unlock()
        anchorLock.lock(); let now = meshAnchors.mapValues { $0.transform }; anchorLock.unlock()
        return frames.map { kf in
            var kf = kf
            let camera = kf.worldToCamera.inverse
            let forward = -SIMD3(camera.columns.2.x, camera.columns.2.y, camera.columns.2.z)
            let target = kf.cameraPosition + forward * 1.5
            var best: (UUID, Float)?
            for id in kf.anchorTransforms.keys {
                guard let current = now[id] else { continue }
                let d = simd_distance(SIMD3(current.columns.3.x, current.columns.3.y, current.columns.3.z), target)
                if best == nil || d < best!.1 { best = (id, d) }
            }
            guard let id = best?.0, let then = kf.anchorTransforms[id], let current = now[id] else { return kf }
            let correction = current * then.inverse
            let corrected = correction * camera
            // ARKit sometimes re-creates a mesh anchor somewhere else, which looks like a jump of a metre or
            // more and has nothing to do with drift (seen on a real scan). Real corrections are far smaller.
            let shift = simd_distance(SIMD3(corrected.columns.3.x, corrected.columns.3.y, corrected.columns.3.z), kf.cameraPosition)
            guard shift < 0.3 else { kf.anchorTransforms = [:]; return kf }
            kf.worldToCamera = corrected.inverse
            kf.cameraPosition = SIMD3(corrected.columns.3.x, corrected.columns.3.y, corrected.columns.3.z)
            kf.anchorTransforms = [:]
            return kf
        }
    }

    static func message(for state: ARCamera.TrackingState) -> String? {
        switch state {
        case .normal: return nil
        case .notAvailable: return String(localized: "Tracking unavailable")
        case .limited(let reason):
            switch reason {
            case .excessiveMotion: return String(localized: "Slow down")
            case .insufficientFeatures: return String(localized: "Point at more detail or turn on lights")
            case .initializing: return String(localized: "Move your phone slowly to start")
            case .relocalizing: return String(localized: "Go back to where you were to resume")
            @unknown default: return String(localized: "Tracking limited")
            }
        }
    }

    /// Downsamples the YCbCr camera image to 256×192 RGB and copies the depth map.
    /// Index of the keyframe whose view is most nearly duplicated by another one (the recent ones are kept).
    static func mostRedundant(_ frames: [Keyframe]) -> Int {
        let n = frames.count
        let forwards = frames.map { f -> SIMD3<Float> in
            let c = f.worldToCamera.inverse
            return -SIMD3(c.columns.2.x, c.columns.2.y, c.columns.2.z)
        }
        let candidates = max(1, n - 20)
        var best = (0, Float.greatestFiniteMagnitude)
        for i in 0..<candidates {
            for j in (i + 1)..<n {
                let d = simd_distance(frames[i].cameraPosition, frames[j].cameraPosition) + (1 - simd_dot(forwards[i], forwards[j]))
                if d < best.1 {
                    let drop = j < candidates && frames[j].sharpness < frames[i].sharpness ? j : i
                    best = (drop, d)
                }
            }
        }
        return best.0
    }

    static func makeKeyframe(_ frame: ARFrame) -> Keyframe? {
        let pb = frame.capturedImage
        guard CVPixelBufferGetPlaneCount(pb) >= 2 else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let W = CVPixelBufferGetWidthOfPlane(pb, 0), H = CVPixelBufferGetHeightOfPlane(pb, 0)
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let w = Keyframe.width, h = Keyframe.height
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for j in 0..<h {
            let sy = min(H - 1, j * H / h)
            for i in 0..<w {
                let sx = min(W - 1, i * W / w)
                let Y = Float(yBase[sy * yStride + sx])
                let cIndex = (sy / 2) * cStride + (sx / 2) * 2
                let cb = Float(cBase[cIndex]) - 128, cr = Float(cBase[cIndex + 1]) - 128
                let o = (j * w + i) * 3
                rgb[o] = UInt8(max(0, min(255, Y + 1.402 * cr)))
                rgb[o + 1] = UInt8(max(0, min(255, Y - 0.344136 * cb - 0.714136 * cr)))
                rgb[o + 2] = UInt8(max(0, min(255, Y + 1.772 * cb)))
            }
        }

        var depth: [Float16] = []
        if let dm = frame.sceneDepth?.depthMap ?? frame.smoothedSceneDepth?.depthMap,
           CVPixelBufferGetPixelFormatType(dm) == kCVPixelFormatType_DepthFloat32 {
            CVPixelBufferLockBaseAddress(dm, .readOnly)
            let dw = CVPixelBufferGetWidth(dm), dh = CVPixelBufferGetHeight(dm)
            let stride = CVPixelBufferGetBytesPerRow(dm)
            if let base = CVPixelBufferGetBaseAddress(dm) {
                depth = [Float16](repeating: 0, count: w * h)
                for j in 0..<h {
                    let row = (base + min(dh - 1, j * dh / h) * stride).assumingMemoryBound(to: Float32.self)
                    for i in 0..<w { depth[j * w + i] = Float16(row[min(dw - 1, i * dw / w)]) }
                }
            }
            CVPixelBufferUnlockBaseAddress(dm, .readOnly)
        }

        // Sharpness: variance of the Laplacian of the green channel.
        var sum: Float = 0, sum2: Float = 0, n: Float = 0
        for j in 1..<(h - 1) {
            for i in 1..<(w - 1) {
                let o = (j * w + i) * 3 + 1
                let lap = 4 * Float(rgb[o]) - Float(rgb[o - 3]) - Float(rgb[o + 3]) - Float(rgb[o - w * 3]) - Float(rgb[o + w * 3])
                sum += lap; sum2 += lap * lap; n += 1
            }
        }
        let sharpness = max(1, sum2 / n - (sum / n) * (sum / n))

        let k = frame.camera.intrinsics
        let sx = Float(w) / Float(W), sy = Float(h) / Float(H)
        let t = frame.camera.transform
        return Keyframe(rgb: rgb, depth: depth, worldToCamera: t.inverse,
                        cameraPosition: SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z),
                        fx: k[0][0] * sx, fy: k[1][1] * sy, cx: k[2][0] * sx, cy: k[2][1] * sy, sharpness: sharpness)
    }

    // MARK: Building the result

    /// Latest copy of every mesh anchor: from the live session when it has them, else the ones we kept. Main queue.
    /// The anchors are immutable snapshots, so their geometry can then be read on any queue (the finish check does).
    func currentMeshAnchors() -> [ARMeshAnchor] {
        anchorLock.lock()
        var byID = meshAnchors
        anchorLock.unlock()
        for case let a as ARMeshAnchor in arView.session.currentFrame?.anchors ?? [] { byID[a.identifier] = a }
        return Array(byID.values)
    }

    /// Collects every mesh anchor into one world-space mesh.
    func collectMesh() -> MeshData {
        let anchors = currentMeshAnchors()
        var mesh = MeshData()
        for a in anchors { mesh.append(Self.meshData(from: a)) }
        return mesh
    }

    static func meshData(from anchor: ARMeshAnchor) -> MeshData {
        let g = anchor.geometry
        let t = anchor.transform
        var m = MeshData()
        let v = g.vertices, n = g.normals
        m.positions.reserveCapacity(v.count)
        let vp = v.buffer.contents() + v.offset
        for i in 0..<v.count {
            let p = (vp + i * v.stride).assumingMemoryBound(to: Float.self)
            let w = t * SIMD4(p[0], p[1], p[2], 1)
            m.positions.append(SIMD3(w.x, w.y, w.z))
        }
        let np = n.buffer.contents() + n.offset
        let rot = simd_float3x3(SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z),
                                SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z),
                                SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z))
        if n.count == v.count {
            for i in 0..<n.count {
                let p = (np + i * n.stride).assumingMemoryBound(to: Float.self)
                m.normals.append(simd_normalize(rot * SIMD3(p[0], p[1], p[2])))
            }
        }
        let f = g.faces
        let fp = f.buffer.contents()
        m.indices.reserveCapacity(f.count * 3)
        for i in 0..<(f.count * f.indexCountPerPrimitive) {
            if f.bytesPerIndex == 4 {
                m.indices.append(fp.load(fromByteOffset: i * 4, as: UInt32.self))
            } else {
                m.indices.append(UInt32(fp.load(fromByteOffset: i * 2, as: UInt16.self)))
            }
        }
        if let c = g.classification, c.count == f.count {
            let cp = c.buffer.contents() + c.offset
            for i in 0..<c.count { m.faceClasses.append(cp.load(fromByteOffset: i * c.stride, as: UInt8.self)) }
        }
        return m
    }

    /// Colours each vertex from the keyframes that saw it best (visible in depth, facing the camera, closest).
    func colourize(_ mesh: inout MeshData, progress: (Double) -> Void) {
        Self.colourize(&mesh, frames: correctedKeyframes(), progress: progress)
    }

    /// The same, from keyframes taken earlier (plan E2: processing no longer reads them from the scanner).
    static func colourize(_ mesh: inout MeshData, frames: [Keyframe], progress: (Double) -> Void) {
        guard !frames.isEmpty else { return }
        let w = Keyframe.width, h = Keyframe.height
        var colors = [SIMD3<UInt8>](repeating: SIMD3(170, 170, 170), count: mesh.vertexCount)
        let hasNormals = mesh.hasNormals
        for i in 0..<mesh.vertexCount {
            if i % 20000 == 0 { progress(Double(i) / Double(max(1, mesh.vertexCount))) }
            let p = mesh.positions[i]
            var best: Float = 0
            var found = 0
            for kf in frames.reversed() {
                let c = kf.worldToCamera * SIMD4(p, 1)
                let z = -c.z
                guard z > 0.1 else { continue }
                let u = kf.fx * c.x / z + kf.cx
                let v = kf.cy - kf.fy * c.y / z
                guard u >= 0, v >= 0, u < Float(w - 1), v < Float(h - 1) else { continue }
                let ui = Int(u), vi = Int(v)
                if !kf.depth.isEmpty {
                    let d = Float(kf.depth[vi * w + ui])
                    if d > 0 && abs(d - z) > 0.04 + 0.02 * z { continue }
                }
                var facing: Float = 1
                if hasNormals {
                    let toCam = simd_normalize(kf.cameraPosition - p)
                    facing = simd_dot(mesh.normals[i], toCam)
                    if facing < 0.15 { continue }
                }
                let score = facing / (0.3 + z)
                if score > best {
                    best = score
                    let o = (vi * w + ui) * 3
                    colors[i] = SIMD3(kf.rgb[o], kf.rgb[o + 1], kf.rgb[o + 2])
                }
                found += 1
                if found >= 4 { break }
            }
        }
        mesh.colors = colors
        progress(1)
    }

    func clearKeyframes() {
        lock.lock(); keyframes.removeAll(); lock.unlock()
    }
}
