import SwiftUI
import ARKit
import RoomPlan
import RealityKit  // with SwiftUI: ObjectCaptureSession lives in their cross-import overlay on the iOS 26 SDK

/// Plan H2. What this iPhone or iPad can capture, asked in one place by the Home tiles and the first-run guide.
/// On a LiDAR device every mode is supported, so nothing changes there.
/// Main actor: `ObjectCaptureSession.isSupported` is main-actor isolated, and every caller is a view.
@MainActor
enum DeviceSupport {
    /// The short reason shown on a dimmed tile.
    static let lidarReason = String(localized: "Needs a LiDAR iPhone or iPad Pro")

    /// RoomPlan (Room mode).
    static var roomCapture: Bool { RoomCaptureSession.isSupported }
    /// ARKit scene mesh from the LiDAR sensor (Space and Pipes; also what "has LiDAR" means here).
    static var sceneMesh: Bool { ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) }
    /// Guided Object Capture (iOS 17).
    static var objectCapture: Bool { ObjectCaptureSession.isSupported }
    /// On-device photogrammetry (Photos mode, and the reconstruction step of Object mode).
    static var photogrammetry: Bool { PhotogrammetrySession.isSupported }
    /// Plain ARKit world tracking (360 Photo, Tour, Measure). 360 photos use the high-resolution video format when
    /// ARKit recommends one and the default format otherwise, so they need nothing more.
    static var worldTracking: Bool { ARWorldTrackingConfiguration.isSupported }

    /// True when the device has the LiDAR sensor.
    static var hasLiDAR: Bool { sceneMesh }

    static func isSupported(_ mode: CaptureMode) -> Bool {
        switch mode {
        case .room: return roomCapture
        case .space, .pipes: return sceneMesh
        case .object: return objectCapture
        case .photos: return photogrammetry
        case .measure, .panorama, .tour: return worldTracking
        }
    }

    /// Whether the mode needs the LiDAR sensor (for the guide's list), independent of this device.
    static func needsLiDAR(_ mode: CaptureMode) -> Bool {
        switch mode {
        case .room, .space, .pipes, .object, .photos: return true
        case .measure, .panorama, .tour: return false
        }
    }

    /// The short reason shown on the tile when the mode can't run here, or nil when it can.
    static func shortReason(_ mode: CaptureMode) -> String? {
        if isSupported(mode) { return nil }
        return needsLiDAR(mode) ? lidarReason : String(localized: "Needs ARKit, which this device doesn't support")
    }

    /// The longer explanation shown when a dimmed tile is tapped.
    static func explanation(_ mode: CaptureMode) -> String {
        switch mode {
        case .room: return String(localized: "Room scanning uses Apple's RoomPlan, which needs the LiDAR sensor of an iPhone Pro (12 Pro or newer) or iPad Pro.")
        case .space: return String(localized: "Space scanning builds its 3D mesh from the LiDAR sensor of an iPhone Pro (12 Pro or newer) or iPad Pro.")
        case .pipes: return String(localized: "Pipe surveys measure with the LiDAR sensor of an iPhone Pro (12 Pro or newer) or iPad Pro.")
        case .object: return String(localized: "Guided Object Capture needs an iPhone Pro (12 Pro or newer) or iPad Pro with a LiDAR sensor.")
        case .photos: return String(localized: "Building a model from photos on the device needs an iPhone Pro (12 Pro or newer) or iPad Pro with a LiDAR sensor.")
        case .measure, .panorama, .tour: return String(localized: "This needs ARKit world tracking, which this device doesn't support.")
        }
    }
}
