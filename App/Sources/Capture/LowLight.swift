import Foundation

/// "Too dark for good photos" (plan E3), from ARKit's light estimate (`ARFrame.lightEstimate.ambientIntensity`,
/// lumens; about 1000 is a well-lit room). Foundation only, so Tests/LowLight checks it. Used on the ARSession
/// delegate queue (the main queue in this app).
struct LowLightGate {
    /// Below this the warning shows.
    static let darkBelow: Double = 150
    /// It clears only above this, so it doesn't flicker at the edge.
    static let clearAbove: Double = 220
    /// The estimate is read at most this often (seconds): twice a second.
    static let interval: TimeInterval = 0.5

    private(set) var dark = false
    private var lastCheck: TimeInterval?

    /// Feeds one frame's estimate (nil when ARKit has none). Returns true when `dark` changed.
    mutating func update(_ intensity: Double?, at now: TimeInterval) -> Bool {
        if let last = lastCheck, now - last < Self.interval { return false }
        lastCheck = now
        // No estimate: keep what we had.
        guard let intensity, intensity.isFinite else { return false }
        let was = dark
        if dark {
            if intensity > Self.clearAbove { dark = false }
        } else if intensity < Self.darkBelow {
            dark = true
        }
        return dark != was
    }

    mutating func reset() {
        dark = false
        lastCheck = nil
    }
}
