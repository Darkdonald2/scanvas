import SwiftUI
import ARKit
import AVFoundation

/// The phone's torch while ARKit runs the camera (plan E3). Main thread.
enum Torch {
    /// Whether the camera ARKit uses has a torch. Read once.
    static let isAvailable: Bool = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera?.hasTorch ?? false

    /// Switches the torch on or off. Returns false when that couldn't be done.
    @discardableResult
    static func set(_ on: Bool) -> Bool {
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera, device.hasTorch else { return false }
        let mode: AVCaptureDevice.TorchMode = on ? .on : .off
        guard device.isTorchModeSupported(mode) else { return false }
        do {
            try device.lockForConfiguration()
            device.torchMode = mode
            device.unlockForConfiguration()
            return true
        } catch {
            return false
        }
    }
}

/// A small round torch switch, shown next to the "Too dark" message.
struct TorchButton: View {
    var on: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: on ? "flashlight.on.fill" : "flashlight.off.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(on ? Color.black : Color.white)
                .frame(width: 34, height: 34)
                .background(on ? AnyShapeStyle(Color.yellow) : AnyShapeStyle(.ultraThinMaterial), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? "Turn the torch off" : "Turn the torch on")
    }
}
