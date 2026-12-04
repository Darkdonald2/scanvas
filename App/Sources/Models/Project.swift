import Foundation

/// What kind of capture a project holds.
enum ScanKind: String, Codable, CaseIterable {
    case room      // RoomPlan: walls, doors, windows, furniture
    case space     // LiDAR mesh of any size of space
    case object    // Object Capture / photos → textured model
    case pipe      // Drainage pipe survey: traced runs + LiDAR scan + photos
    case panorama  // 360 photo: guided shots stitched into an equirectangular panorama
    case tour      // Several linked 360 photos you can walk between

    var title: String {
        switch self {
        case .room: return "Room"
        case .space: return "Space"
        case .object: return "Object"
        case .pipe: return "Pipes"
        case .panorama: return "360"
        case .tour: return "Tour"
        }
    }

    var symbol: String {
        switch self {
        case .room: return "square.split.bottomrightquarter"
        case .space: return "cube.transparent"
        case .object: return "shippingbox"
        case .pipe: return "point.topleft.down.curvedto.point.bottomright.up"
        case .panorama: return "pano"
        case .tour: return "figure.walk"
        }
    }
}

struct ScanProject: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var kind: ScanKind
    var created = Date()
    var summary = ""
    /// Plan E1. Optional so project.json files written before them still decode (synthesised Codable reads a
    /// missing optional as nil and leaves the key out when it is nil). A folder is just this string: one level,
    /// and it disappears from the home screen when no project uses it.
    var folder: String?
    /// The user's own notes, several lines.
    var notes: String?
    /// Where the scan was taken, typed by the user (no location permission or GPS).
    var place: String?
}

/// The files a project folder can hold. Not every project has every file.
enum ProjectFile {
    static let info = "project.json"
    static let plan = "plan.json"           // PlanModel (rooms)
    static let rooms = "rooms.json"         // raw RoomPlan CapturedRoom array
    static let roomUSDZ = "roomplan.usdz"   // Apple's own parametric model
    static let mesh = "mesh.bin"            // MeshData (spaces, rooms, objects)
    static let model = "model.usdz"         // textured Object Capture model
    static let textured = "textured.bin"    // TexturedMesh (photo-textured spaces) + tex_<n>.jpg
    static let keyframes = "Keyframes"      // photos kept while scanning a space
    static let thumbnail = "thumb.jpg"
    static let images = "Images"            // Object Capture photos
    static let checkpoint = "Checkpoint"
    static let pipes = "pipes.json"         // PipeSurvey
    static let pipePhotos = "PipePhotos"    // full-resolution survey photos
    static let panorama = "panorama.jpg"    // stitched 360 photo (equirectangular, GPano tags)
    static let tour = "tour.json"           // Tour: the stops and where they are
    static let tourStops = "Stops"          // one folder per tour stop: its photos, shots.json and pano.jpg
    static let panoShots = "PanoShots"      // the 360 capture's photos and shots.json, kept for stitching again
    static let measurements = "measurements.json" // [SavedMeasurement] made in the 3D viewer (model coordinates)
    static let pinnedNotes = "notes.json"   // [PinnedNote] pinned in the 3D viewer (model coordinates), plan F1
    static let notePhotos = "Notes"         // the pinned notes' photos, <note id>.jpg, at most 2048 px
}
