import SwiftUI
import QuickLook
import ARKit
import SceneKit

// Plan G3, step 1: "View in AR" with Apple's Quick Look (QLPreviewController + ARQuickLookPreviewItem). No custom
// ARView placement (that was the plan's optional second step and is not built).
//
// Which USDZ is shown:
// - Object: `model.usdz` from Object Capture (RealityKit writes it in metres).
// - Room: Apple's `roomplan.usdz` (CapturedRoom.export, metres) when the scan has it.
// - Space (and Object or Room scans missing their file): a USDZ made on demand from the scan with the same SceneKit
//   path as Export › Mesh · USDZ (`SCNScene.write`), photo-textured when the scan has textures, into
//   Caches/ARView/<project id>.usdz. It is reused until the scan's files change.
//
// Scale: Scanvas models are in ARKit metres (1 unit = 1 m). The made-on-demand file is written by SceneKit's own USD
// exporter, which sets no unit explicitly from our side (`SCNScene.write(to:options: nil ...)`); whether it records
// metersPerUnit = 1 could not be checked here (no Mac or USD tools). If Quick Look ever shows a Space model about
// 100 times too small, that metadata is the cause. Quick Look's AR mode lets people pinch to resize (not disabled).

enum ARModelError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let s): return s
        }
    }
}

enum ARModelFile {
    static var cacheFolder: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("ARView", isDirectory: true)
    }

    /// The USDZ that already exists for this scan, if any (Object Capture's or RoomPlan's own file).
    static func existing(kind: ScanKind, folder: URL) -> URL? {
        let fm = FileManager.default
        if kind == .object {
            let model = folder.appendingPathComponent(ProjectFile.model)
            if fm.fileExists(atPath: model.path) { return model }
        }
        if kind == .room {
            let room = folder.appendingPathComponent(ProjectFile.roomUSDZ)
            if fm.fileExists(atPath: room.path) { return room }
        }
        return nil
    }

    /// The file to show: the existing one, a cached one still newer than the scan, or a new one. Background thread.
    /// `progress` (main queue) gets a step name and a fraction when known.
    static func prepare(id: UUID, kind: ScanKind, folder: URL,
                        progress: @escaping (String, Double?) -> Void) throws -> URL {
        if let url = existing(kind: kind, folder: folder) { return url }
        let fm = FileManager.default
        try fm.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        let target = cacheFolder.appendingPathComponent(id.uuidString + ".usdz")
        if fm.fileExists(atPath: target.path), modified(target) >= newestSource(folder) { return target }

        report(progress, String(localized: "Reading the scan…"), nil)
        guard let scene = scene(kind: kind, folder: folder) else {
            throw ARModelError.message(String(localized: "This scan has no 3D model to show."))
        }
        centre(scene)
        report(progress, String(localized: "Making the AR model…"), 0)
        let temp = cacheFolder.appendingPathComponent(id.uuidString + "-new.usdz")
        try? fm.removeItem(at: temp)
        var lastShown = -1
        let ok = scene.write(to: temp, options: nil, delegate: nil) { fraction, _, _ in
            let percent = Int(fraction * 100)
            if percent != lastShown {
                lastShown = percent
                report(progress, String(localized: "Making the AR model…"), Double(fraction))
            }
        }
        guard ok, fm.fileExists(atPath: temp.path) else {
            try? fm.removeItem(at: temp)
            throw ARModelError.message(String(localized: "Couldn't make the AR model (SceneKit could not write the USDZ)."))
        }
        try? fm.removeItem(at: target)
        try fm.moveItem(at: temp, to: target)
        return target
    }

    private static func report(_ progress: @escaping (String, Double?) -> Void, _ step: String, _ fraction: Double?) {
        DispatchQueue.main.async { progress(step, fraction) }
    }

    private static func modified(_ url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate ?? .distantPast
    }

    /// The newest of the files a model is made from.
    private static func newestSource(_ folder: URL) -> Date {
        var newest = Date.distantPast
        for name in [ProjectFile.textured, ProjectFile.mesh, ProjectFile.plan, ProjectFile.model] {
            let d = modified(folder.appendingPathComponent(name))
            if d > newest { newest = d }
        }
        return newest
    }

    /// The model as Export › Mesh · USDZ writes it: photo textures at full size where the scan has them.
    private static func scene(kind: ScanKind, folder: URL) -> SCNScene? {
        if kind == .object {
            let model = folder.appendingPathComponent(ProjectFile.model)
            if let s = try? SCNScene(url: model, options: nil) { return s }
        }
        if kind == .room {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(ProjectFile.plan)),
                  let plan = try? JSONDecoder().decode(PlanModel.self, from: data) else { return nil }
            return SceneExport.scene(parts: PlanMesher.parts(plan))
        }
        if let t = try? TexturedMesh(contentsOf: folder.appendingPathComponent(ProjectFile.textured)), !t.pages.isEmpty {
            return SceneExport.texturedScene(t, folder: folder, dollhouse: false)
        }
        guard var m = try? MeshData(contentsOf: folder.appendingPathComponent(ProjectFile.mesh)), !m.isEmpty else { return nil }
        // Quick Look slows down on very large meshes; 2 cm detail is plenty at arm's length.
        if m.triangleCount > 1_000_000 { m = m.simplified(cell: 0.02) }
        return SceneExport.scene(parts: [(kind == .object ? "Object" : "Scan", m)])
    }

    /// Moves the model so it stands on its own origin (centre of its footprint at x = z = 0, lowest point at y = 0),
    /// which is where Quick Look puts it. Scans are stored where ARKit's session started, often metres away.
    private static func centre(_ scene: SCNScene) {
        let (lo, hi) = scene.rootNode.boundingBox
        guard lo.x <= hi.x else { return }
        let holder = SCNNode()
        holder.name = "Model"
        for child in scene.rootNode.childNodes {
            child.removeFromParentNode()
            holder.addChildNode(child)
        }
        let cx = (lo.x + hi.x) / 2
        let cz = (lo.z + hi.z) / 2
        holder.position = SCNVector3(-cx, -lo.y, -cz)
        scene.rootNode.addChildNode(holder)
    }
}

/// Presents Quick Look from UIKit (its Done button and AR tab then work as in Files). Main thread.
final class ARQuickLookPresenter: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
    private static var current: ARQuickLookPresenter?
    private let url: URL

    private init(url: URL) {
        self.url = url
        super.init()
    }

    /// False when there is no screen to present from.
    @discardableResult
    static func present(_ url: URL) -> Bool {
        guard let top = topController() else { return false }
        let presenter = ARQuickLookPresenter(url: url)
        current = presenter
        let controller = QLPreviewController()
        controller.dataSource = presenter
        controller.delegate = presenter
        top.present(controller, animated: true)
        return true
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first else { return nil }
        var top = window.rootViewController
        while let shown = top?.presentedViewController, !shown.isBeingDismissed { top = shown }
        return top
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        let item = ARQuickLookPreviewItem(fileAt: url)
        // People can pinch to resize; a whole room at full size is rarely what they want to keep.
        item.allowsContentScaling = true
        return item
    }

    func previewControllerDidDismiss(_ controller: QLPreviewController) {
        if ARQuickLookPresenter.current === self { ARQuickLookPresenter.current = nil }
    }
}

/// "View in AR": explains what will happen, makes the USDZ if needed (with progress), then opens Quick Look.
struct ARViewSheet: View {
    let project: ScanProject
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @State private var step = String(localized: "Getting the model ready…")
    @State private var fraction: Double?
    @State private var ready: URL?
    @State private var failure: String?
    @State private var started = false

    private var bigModel: Bool { project.kind == .room || project.kind == .space }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "arkit").font(.system(size: 48)).foregroundStyle(.tint)
                if bigModel {
                    Text("Shown at real size; pinch to shrink")
                        .font(.headline).multilineTextAlignment(.center)
                    Text("A whole room at full size fills the space around you. In AR, pinch with two fingers to make it a dollhouse you can walk around, and drag to move it.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                } else {
                    Text("Shown at real size")
                        .font(.headline)
                    Text("Point the phone at a table or the floor. Drag to move the model, twist to turn it, pinch to resize.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                Text("Tap AR at the top of the preview to place it in the room.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Spacer().frame(height: 4)
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                } else if let ready {
                    Button {
                        if !ARQuickLookPresenter.present(ready) { failure = String(localized: "Couldn't open Quick Look.") }
                    } label: {
                        Label("Open in AR", systemImage: "arkit").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                } else {
                    VStack(spacing: 8) {
                        if let fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView()
                        }
                        Text(step).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("View in AR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .onAppear(perform: start)
    }

    private func start() {
        guard !started else { return }
        started = true
        let id = project.id, kind = project.kind, folder = self.folder
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let url = try ARModelFile.prepare(id: id, kind: kind, folder: folder) { s, f in
                    step = s
                    fraction = f
                }
                DispatchQueue.main.async { ready = url }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { failure = message }
            }
        }
    }
}
