import ARKit
import RealityKit
import SwiftUI
import UIKit
import QuartzCore

/// The coverage view (plan A4): the live LiDAR mesh tinted by how well the photos taken so far cover it.
/// Green: well photographed. Amber: weak (far, oblique or blurred). Nothing: not photographed yet, so the camera
/// image shows through and the user sees what is still missing.
///
/// RealityKit's own scene-understanding mesh cannot be coloured per face, so this builds its own entities from the
/// `ARMeshAnchor`s: one `AnchorEntity` per mesh anchor (at the anchor's transform, moved when ARKit moves the
/// anchor) holding up to two `ModelEntity`s, one per level, each with a see-through `UnlitMaterial`.
///
/// Everything lives in this type (plus the pure logic in `CoverageOverlayLogic.swift`), so the feature can be
/// removed cleanly if it proves too heavy on the phone. Settings › Coverage view turns it off entirely (the scan
/// screen then never creates one).
///
/// Budget: tracking matters more than this view.
/// - An anchor's overlay is rebuilt only when its geometry or `coverage.version` changed since it was built;
///   at most `anchorsPerPass` anchors per pass and at most `maxPassesPerSecond` passes a second, nearest first
///   (with one slot for an anchor that has waited too long, see `CoverageOverlayLogic.pick`).
/// - Reading the geometry, classifying faces and building the vertex and index arrays happen on a serial utility
///   queue. Only `MeshResource.generate` and the entity changes run on the main thread.
/// - The main-thread part of each pass is timed. If it averages over 12 ms across 2 s, the pass rate halves (and
///   a line is logged); it creeps back up when passes are cheap again (`OverlayThrottle`).
///
/// Threads: every method here is called on the main queue (the scanner's ARSession delegate queue is the main
/// queue). The only work elsewhere is the block on `queue`, which touches nothing but its own copies, the held
/// (immutable) `ARMeshAnchor`s and the lock-protected `Coverage`.
///
/// Holding anchors: the overlay keeps the latest `ARMeshAnchor` instance for each identifier and reads its
/// geometry buffers later, on the utility queue, instead of copying them inside the delegate callback (copying
/// every updated anchor on every callback would cost main-thread time for anchors that may never be rebuilt).
/// This is safe because an `ARMeshAnchor` is immutable: ARKit delivers a new instance with new geometry on each
/// update and never rewrites the buffers of one it has handed out, and holding the instance keeps its
/// `ARMeshGeometry` and `MTLBuffer`s alive. `MeshScanner` already relies on this: it keeps anchors in `meshAnchors`
/// and reads their geometry after the session has moved on (`collectMesh`).
final class CoverageOverlay {
    private struct Entry {
        var anchor: ARMeshAnchor
        /// Increases whenever a new geometry object arrives for this anchor.
        var geometryStamp = 1
        var builtStamp: Int?
        var builtVersion: Int?
        var firstSeen: TimeInterval
        var lastBuilt: TimeInterval?
        let root: AnchorEntity
        var good: ModelEntity?
        var weak: ModelEntity?
    }

    private struct Job {
        let id: UUID
        let anchor: ARMeshAnchor
        let stamp: Int
    }

    /// One anchor's geometry, copied out of its Metal buffers.
    private struct Geometry {
        let vertices: [SIMD3<Float>]
        let faces: [UInt32]
    }

    private struct Built {
        let id: UUID
        let stamp: Int
        let parts: OverlayParts
    }

    private weak var arView: ARView?
    private let coverage: Coverage
    private var entries: [UUID: Entry] = [:]
    private let queue = DispatchQueue(label: "scanvas.coverage-overlay", qos: .utility)
    /// A pass is being built on `queue`; no new pass starts until it has been applied.
    private var busy = false
    private var lastPass: TimeInterval = 0
    private var throttle = OverlayThrottle()
    /// Bumped by `removeAll()`, so a pass still in flight is thrown away.
    private var generation = 0
    private var rebuilds = 0
    private var meshErrors = 0
    private var hidingWireframe = false
    private let goodMaterial: UnlitMaterial
    private let weakMaterial: UnlitMaterial

    /// Called on the main queue with true when RealityKit's own wireframe should be hidden (the overlay is showing
    /// colours) and false when it should come back.
    var onHideWireframe: ((Bool) -> Void)?

    /// The eye button. Hidden: no passes run and every overlay entity is disabled.
    var visible = true {
        didSet {
            guard visible != oldValue else { return }
            for e in entries.values { e.root.isEnabled = visible }
            updateWireframe()
        }
    }

    init(arView: ARView, coverage: Coverage) {
        self.arView = arView
        self.coverage = coverage
        goodMaterial = Self.material(.systemGreen, opacity: CoverageOverlayLimits.goodOpacity)
        weakMaterial = Self.material(.systemOrange, opacity: CoverageOverlayLimits.weakOpacity)
    }

    /// See-through unlit colour. `blending = .transparent(opacity:)` (iOS 15+, so fine for iOS 17) is the explicit
    /// way to make an `UnlitMaterial` see-through; it does not rely on how the colour's alpha is treated.
    private static func material(_ colour: UIColor, opacity: Float) -> UnlitMaterial {
        var m = UnlitMaterial(color: colour)
        m.blending = .transparent(opacity: .init(scale: opacity))
        return m
    }

    // MARK: Anchors (main queue, from the ARSession delegate)

    /// New or updated anchors. Only `ARMeshAnchor`s are used; anything else is ignored.
    func update(_ anchors: [ARAnchor]) {
        guard let arView else { return }
        let now = CACurrentMediaTime()
        for case let a as ARMeshAnchor in anchors {
            if var e = entries[a.identifier] {
                // Compare while both instances are alive, so a reused address can't hide a change.
                if e.anchor.geometry !== a.geometry { e.geometryStamp += 1 }
                if e.anchor.transform != a.transform { e.root.transform = Transform(matrix: a.transform) }
                e.anchor = a
                entries[a.identifier] = e
            } else {
                let root = AnchorEntity(world: a.transform)
                root.isEnabled = visible
                arView.scene.addAnchor(root)
                entries[a.identifier] = Entry(anchor: a, firstSeen: now, root: root)
            }
        }
    }

    /// Anchors ARKit removed: their overlay goes too.
    func remove(_ anchors: [ARAnchor]) {
        for case let a as ARMeshAnchor in anchors {
            guard let e = entries.removeValue(forKey: a.identifier) else { continue }
            e.root.removeFromParent()
        }
    }

    /// Removes every overlay entity (end of the scan) and gives the wireframe back.
    func removeAll() {
        generation += 1
        busy = false
        for e in entries.values { e.root.removeFromParent() }
        entries.removeAll()
        if hidingWireframe {
            hidingWireframe = false
            onHideWireframe?(false)
        }
    }

    // MARK: Passes (main queue, from the frame callback)

    /// Called for every camera frame. Starts a pass when one is due and none is in flight.
    func tick(cameraPosition: SIMD3<Float>) {
        updateWireframe()
        guard visible, !busy else { return }
        let now = CACurrentMediaTime()
        guard now - lastPass >= throttle.interval else { return }
        lastPass = now
        // Nothing photographed yet: every face would be clear.
        guard coverage.cellCount > 0 else { return }
        let started = now
        let version = coverage.version
        var candidates: [OverlayCandidate<UUID>] = []
        candidates.reserveCapacity(entries.count)
        for (id, e) in entries {
            let t = e.anchor.transform
            let origin = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let d = simd_distance(origin, cameraPosition)
            candidates.append(OverlayCandidate(id: id, distance: d, geometryStamp: e.geometryStamp,
                                               builtStamp: e.builtStamp, builtVersion: e.builtVersion,
                                               firstSeen: e.firstSeen, lastBuilt: e.lastBuilt))
        }
        let ids = CoverageOverlayLogic.pick(candidates, version: version, now: now)
        guard !ids.isEmpty else { return }
        var jobs: [Job] = []
        for id in ids {
            guard let e = entries[id] else { continue }
            jobs.append(Job(id: id, anchor: e.anchor, stamp: e.geometryStamp))
        }
        busy = true
        let scheduling = CACurrentMediaTime() - started
        let gen = generation
        let coverage = self.coverage
        queue.async { [weak self] in
            var built: [Built] = []
            for job in jobs {
                autoreleasepool {
                    var parts = OverlayParts()
                    if let g = CoverageOverlay.copyGeometry(job.anchor) {
                        parts = CoverageOverlayLogic.split(vertices: g.vertices, faces: g.faces,
                                                           transform: job.anchor.transform, coverage: coverage)
                    }
                    built.append(Built(id: job.id, stamp: job.stamp, parts: parts))
                }
            }
            DispatchQueue.main.async {
                self?.apply(built, version: version, generation: gen, scheduling: scheduling)
            }
        }
    }

    /// Main queue: turns a finished pass into meshes. The geometry was classified against `transform` at the time
    /// of the job; if ARKit has moved the anchor since, the entity's transform (set in `update`) moves it along.
    private func apply(_ built: [Built], version: Int, generation gen: Int, scheduling: Double) {
        guard gen == generation else { return }
        busy = false
        let started = CACurrentMediaTime()
        for b in built {
            guard var e = entries[b.id] else { continue }   // removed by ARKit meanwhile
            e.good = place(b.parts.good, in: e.root, existing: e.good, material: goodMaterial)
            e.weak = place(b.parts.weak, in: e.root, existing: e.weak, material: weakMaterial)
            e.builtStamp = b.stamp
            e.builtVersion = version
            e.lastBuilt = started
            entries[b.id] = e
            rebuilds += 1
        }
        let took: Double = CACurrentMediaTime() - started + scheduling
        guard let change = throttle.record(took, at: started) else { return }
        switch change {
        case .slowed(let average, let rate):
            let ms = String(format: "%.1f", average * 1000)
            print("Coverage view: passes took \(ms) ms on average over 2 s; slowing to \(rate) passes a second")
        case .restored(let average, let rate):
            let ms = String(format: "%.1f", average * 1000)
            print("Coverage view: passes take \(ms) ms; back up to \(rate) passes a second")
        }
    }

    /// Puts one level's faces into its entity: replaces the mesh of the existing entity (no new entity), creates
    /// the entity the first time, or disables it when the level has no faces now.
    private func place(_ part: OverlayPart, in root: AnchorEntity, existing: ModelEntity?,
                       material: UnlitMaterial) -> ModelEntity? {
        guard !part.isEmpty, let resource = mesh(part) else {
            existing?.isEnabled = false
            return existing
        }
        if let entity = existing {
            entity.model?.mesh = resource
            entity.isEnabled = true
            return entity
        }
        let entity = ModelEntity(mesh: resource, materials: [material])
        root.addChild(entity)
        return entity
    }

    /// `MeshResource.generate(from:)` throws and must run on the main actor (this is called on the main queue).
    private func mesh(_ part: OverlayPart) -> MeshResource? {
        var d = MeshDescriptor(name: "coverage")
        d.positions = MeshBuffers.Positions(part.positions)
        // Each triangle is sent in both winding orders, so the tint shows whichever way RealityKit takes ARKit's
        // faces to point (only the side facing the camera is drawn, so nothing is blended twice).
        var both: [UInt32] = part.indices
        both.reserveCapacity(part.indices.count * 2)
        var k = 0
        while k + 2 < part.indices.count {
            both.append(part.indices[k])
            both.append(part.indices[k + 2])
            both.append(part.indices[k + 1])
            k += 3
        }
        d.primitives = .triangles(both)
        do {
            return try MeshResource.generate(from: [d])
        } catch {
            meshErrors += 1
            if meshErrors == 1 { print("Coverage view: could not make a mesh: \(error)") }
            return nil
        }
    }

    /// Hides RealityKit's wireframe while the overlay is on and has colours to show; gives it back otherwise.
    private func updateWireframe() {
        let hide = CoverageOverlayLimits.hideWireframe && visible && coverage.cellCount > 0
        guard hide != hidingWireframe else { return }
        hidingWireframe = hide
        onHideWireframe?(hide)
    }

    // MARK: Geometry (utility queue)

    /// The anchor's vertices (anchor space) and triangle indices, copied out of its Metal buffers.
    private static func copyGeometry(_ anchor: ARMeshAnchor) -> Geometry? {
        let g = anchor.geometry
        let v = g.vertices
        let f = g.faces
        guard v.format == .float3, f.indexCountPerPrimitive == 3, v.count > 0, f.count > 0 else { return nil }
        var vertices: [SIMD3<Float>] = []
        vertices.reserveCapacity(v.count)
        let vp = v.buffer.contents() + v.offset
        for i in 0..<v.count {
            let p = (vp + i * v.stride).assumingMemoryBound(to: Float.self)
            vertices.append(SIMD3<Float>(p[0], p[1], p[2]))
        }
        let count = f.count * 3
        var faces: [UInt32] = []
        faces.reserveCapacity(count)
        let fp = f.buffer.contents()
        if f.bytesPerIndex == 4 {
            for i in 0..<count { faces.append(fp.load(fromByteOffset: i * 4, as: UInt32.self)) }
        } else if f.bytesPerIndex == 2 {
            for i in 0..<count { faces.append(UInt32(fp.load(fromByteOffset: i * 2, as: UInt16.self))) }
        } else {
            return nil
        }
        return Geometry(vertices: vertices, faces: faces)
    }

    // MARK: Report

    /// One line for processing.txt: how the overlay did on this phone.
    var summary: String {
        let passes = throttle.passes
        let average: Double = passes > 0 ? throttle.totalTime / Double(passes) : 0
        let ms = String(format: "%.1f", average * 1000)
        var s = "coverage view: \(passes) passes, \(rebuilds) anchor rebuilds, \(ms) ms main thread per pass"
        s += ", slowed \(throttle.slowdowns) times, ended at \(throttle.passesPerSecond) passes a second"
        if meshErrors > 0 { s += ", \(meshErrors) mesh errors" }
        return s
    }
}

/// What the coverage colours mean (plan A4). Shown for a few seconds when recording starts and when the eye
/// button turns the colours on.
struct CoverageLegend: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            row(Circle().fill(Color.green.opacity(0.8)), "Green: well photographed")
            row(Circle().fill(Color.orange.opacity(0.85)), "Amber: weak")
            row(Circle().strokeBorder(Color.white, lineWidth: 1.5), "Clear: not photographed yet")
        }
        .font(.caption.weight(.semibold)).foregroundStyle(.white)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private func row<S: View>(_ swatch: S, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 6) {
            swatch.frame(width: 11, height: 11)
            Text(text)
        }
    }
}
