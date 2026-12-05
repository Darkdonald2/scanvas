import SwiftUI
import ARKit

// Plan B5: adding stops to an existing tour. The capture itself is TourCaptureView with `extending:`; the maths
// (session → tour coordinates) is `TourGraph.Alignment`. This file holds the saved world map and the facing card
// shared with Retake.

/// ARKit's world map, saved at the end of every tour capture so that "Add stops" can find where the phone is
/// without the manual "I'm here" step. Two files in the tour folder:
///
///     worldmap.bin    the ARWorldMap (NSKeyedArchiver, secure coding); not saved above 60 MB
///     worldmap.json   how the map's coordinates relate to the tour's: tour = R(yaw) * map + shift
///                     (`TourGraph.Alignment`), and the size of worldmap.bin it belongs to
///
/// Why the alignment is right:
/// - The map is taken in `TourCaptureView.finish()` straight after the stops were corrected from their ARKit
///   anchors, from the same running session. The stored stop positions are those anchors' positions at that moment,
///   in the session's coordinates at that moment, which are the coordinates the map is saved in. A tour's first
///   capture stores positions in its own session's coordinates, so its map's alignment is identity.
/// - When stops were added in a later session placed by hand, that session's coordinates are not the tour's; its
///   map is saved with the session → tour alignment used for its stops (the one after ARKit's corrections).
/// - A session started with the map and relocalised uses the map's coordinates (ARKit's documented behaviour for
///   `initialWorldMap`), so the saved alignment carries it into the tour's as well.
/// Retake and delete keep the other stops where they are, so a saved map stays valid after them. Relocalisation is
/// only as good as ARKit's match; "Wrong place?" on the capture screen falls back to "I'm here".
enum TourWorldMap {
    static let mapName = "worldmap.bin"
    static let infoName = "worldmap.json"
    static let maxBytes = 60 * 1024 * 1024

    private struct Info: Codable {
        var version = 1
        var yaw: Float
        var shift: [Float]
        var bytes: Int
    }

    struct Saved {
        var map: ARWorldMap
        var alignment: TourGraph.Alignment
    }

    /// The saved map and its alignment, or nil when either file is missing, unreadable or the two don't belong
    /// together. Main thread (unarchiving takes a moment for a large map).
    static func load(folder: URL) -> Saved? {
        let infoURL = folder.appendingPathComponent(infoName)
        let mapURL = folder.appendingPathComponent(mapName)
        guard let infoData = try? Data(contentsOf: infoURL),
              let info = try? JSONDecoder().decode(Info.self, from: infoData), info.shift.count == 3 else { return nil }
        guard let data = try? Data(contentsOf: mapURL), data.count == info.bytes else { return nil }
        guard let map = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: data) else { return nil }
        let shift = SIMD3<Float>(info.shift[0], info.shift[1], info.shift[2])
        return Saved(map: map, alignment: TourGraph.Alignment(yaw: info.yaw, shift: shift))
    }

    /// Asks the running `session` for its world map and writes it with `alignment` (session → tour). Returns a line
    /// for processing.txt. Never fails the tour: any problem just means no map is saved (an older one is kept, and
    /// stays right for its own coordinates). Waits at most about 20 s. Not tied to the main thread on purpose: ARKit
    /// calls back on a queue of its own.
    static func save(from session: ARSession, alignment: TourGraph.Alignment, folder: URL) async -> String {
        await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
            let once = Once()
            session.getCurrentWorldMap { map, error in
                guard let map else {
                    let reason = error?.localizedDescription ?? "no map"
                    once.run { done.resume(returning: "world map: not saved (\(reason))") }
                    return
                }
                DispatchQueue.global(qos: .utility).async {
                    let note = write(map, alignment: alignment, folder: folder)
                    once.run { done.resume(returning: note) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                once.run { done.resume(returning: "world map: not saved (ARKit took too long)") }
            }
        }
    }

    /// Background thread.
    private static func write(_ map: ARWorldMap, alignment: TourGraph.Alignment, folder: URL) -> String {
        let infoURL = folder.appendingPathComponent(infoName)
        let mapURL = folder.appendingPathComponent(mapName)
        do {
            let data = try NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true)
            let mb = String(format: "%.1f", Double(data.count) / 1_048_576)
            guard data.count <= maxBytes else { return "world map: not saved, \(mb) MB is over the 60 MB limit" }
            // The info file goes first and comes back last, so a map is never read with another map's alignment.
            try? FileManager.default.removeItem(at: infoURL)
            try data.write(to: mapURL, options: .atomic)
            let s = alignment.shift
            let info = Info(yaw: alignment.yaw, shift: [s.x, s.y, s.z], bytes: data.count)
            try JSONEncoder().encode(info).write(to: infoURL, options: .atomic)
            return "world map: saved, \(mb) MB, \(map.anchors.count) anchors"
        } catch {
            return "world map: not saved (\(error.localizedDescription))"
        }
    }

    /// Runs its block once, from whichever thread gets there first.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func run(_ block: () -> Void) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { block() }
        }
    }
}

/// The facing step of Retake and Add stops: the middle of a stop's old panorama with a cross on its centre, to
/// match by pointing the phone so the cross on the screen (`crosshair`) sits on the same thing.
struct TourFacingCard: View {
    var image: UIImage?
    var loaded: Bool
    var title: LocalizedStringKey
    var detail: LocalizedStringKey
    var note: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Color.black.opacity(0.4)
                    if !loaded { ProgressView() } else { Image(systemName: "photo").foregroundStyle(.secondary) }
                }
                Image(systemName: "plus").font(.system(size: 22, weight: .bold)).foregroundStyle(.yellow)
                    .shadow(color: .black, radius: 1)
            }
            .frame(width: 120, height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.5), lineWidth: 1))
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.footnote.weight(.semibold))
                Text(detail).font(.caption2)
                Text(note).font(.caption2.weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    /// The cross in the middle of the camera view.
    static var crosshair: some View {
        Image(systemName: "plus").font(.system(size: 34, weight: .bold)).foregroundStyle(.yellow)
            .shadow(color: .black, radius: 1)
            .allowsHitTesting(false)
    }
}
