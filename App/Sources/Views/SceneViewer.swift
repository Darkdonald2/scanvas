import SwiftUI
import SceneKit

enum ViewMode: String, CaseIterable {
    case inside = "Inside", outside = "Outside"
}

/// A saved measurement the viewer draws on top of the model. Points are in the scene root's coordinates,
/// which are the model's stored coordinates (see `SceneViewer.Coordinator.modelPoint`).
struct MeasureOverlay: Equatable {
    var id: UUID
    var a: SIMD3<Float>
    var b: SIMD3<Float>
    var text: String
    var highlighted = false
}

/// Asks the viewer to turn the camera toward a measurement; a new `token` repeats the request.
struct MeasureFocus: Equatable {
    var a: SIMD3<Float>
    var b: SIMD3<Float>
    var token: Int
}

/// What a tap with the measuring tool produced. Points are in the model's stored coordinates.
enum MeasureEvent {
    case firstPoint
    case distance(SIMD3<Float>, SIMD3<Float>)
    case height(floor: SIMD3<Float>, ceiling: SIMD3<Float>)
    /// Height mode: `ceiling` / `floor` is true when nothing was found in that direction.
    case heightMissing(ceiling: Bool, floor: Bool)
    /// Height mode in a Room scan: floor (Y = 0) to the room plan's ceiling height, straight through the tapped point.
    case heightFromPlan(floor: SIMD3<Float>, ceiling: SIMD3<Float>)
}

/// 3D viewer. Outside: orbit around a dollhouse view (walls nearest you are see-through).
/// Inside: stand in the space, drag to look around, use the joystick to walk. Tap-to-measure works in both:
/// two taps measure a distance, or (height mode) one tap measures floor to ceiling straight through that point.
struct SceneViewer: UIViewRepresentable {
    var scene: SCNScene
    var mode: ViewMode
    var floorY: Float
    var measuring: Bool
    /// Joystick: x = strafe right, y = forward, each −1…1.
    var move: SIMD2<Float> = .zero
    /// Up/down: +1 rises, −1 sinks.
    var lift: Float = 0
    var resetToken = 0
    /// Plan G1 "Add view": a new token reports the camera's pose (model coordinates) through `onPose`.
    var poseRequest: ViewPoseRequest? = nil
    var onMeasure: (Float?) -> Void
    /// One tap measures floor-to-ceiling height (rays along the model's +Y / −Y) instead of a distance.
    var heightMode = false
    /// Saved measurements to draw with labels.
    var overlays: [MeasureOverlay] = []
    var focus: MeasureFocus? = nil
    /// Called on the main thread with the points of each measurement (both modes).
    var onEvent: ((MeasureEvent) -> Void)? = nil
    /// Room scans: the room plan's ceiling height. Room models have no ceiling surface, so height mode reports
    /// floor (model Y = 0, the plan's floor) to this height at the tapped point instead of casting rays.
    var planCeiling: Float? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = UIColor(white: 0.08, alpha: 1)
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X
        view.rendersContinuously = true
        view.delegate = context.coordinator
        view.scene = scene
        let c = context.coordinator
        c.view = view
        view.addGestureRecognizer(UITapGestureRecognizer(target: c, action: #selector(Coordinator.tapped(_:))))
        c.look.addTarget(c, action: #selector(Coordinator.looked(_:)))
        c.zoom.addTarget(c, action: #selector(Coordinator.zoomed(_:)))
        view.addGestureRecognizer(c.look)
        view.addGestureRecognizer(c.zoom)
        c.apply(mode)
        c.drawOverlays()
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        let c = context.coordinator
        let old = c.parent
        c.parent = self
        if let r = poseRequest, r.token != old.poseRequest?.token { c.reportPose(r) }
        let sceneChanged = view.scene !== scene
        if sceneChanged {
            view.scene = scene
            c.reset()
            c.apply(mode, keepCamera: true)
        } else if old.mode != mode || old.resetToken != resetToken {
            c.apply(mode)
        }
        if !measuring || old.heightMode != heightMode { c.reset() }
        if sceneChanged || old.overlays != overlays { c.drawOverlays() }
        if let f = focus, f != old.focus { c.focus(on: f) }
    }

    final class Coordinator: NSObject, SCNSceneRendererDelegate {
        var parent: SceneViewer
        weak var view: SCNView?
        let look = UIPanGestureRecognizer()
        let zoom = UIPinchGestureRecognizer()
        private let camera = SCNNode()
        private var yaw: Float = 0, pitch: Float = 0
        private var lastTime: TimeInterval = 0
        private var points: [SCNVector3] = []
        private let markers = SCNNode()
        /// Saved measurements (lines, dots and labels).
        private let saved = SCNNode()
        /// Category of everything the viewer draws itself, so taps and rays pass through it.
        static let overlayMask = 1 << 20

        init(_ parent: SceneViewer) {
            self.parent = parent
            super.init()
            camera.camera = SCNCamera()
            // Measurement markers live in their own category (overlayMask); make sure the camera draws every category.
            camera.camera?.categoryBitMask = -1
            camera.camera?.zNear = 0.03
            camera.camera?.zFar = 500
            camera.name = "viewer-camera"
        }

        private var bounds: (SIMD3<Float>, SIMD3<Float>) {
            guard let scene = view?.scene else { return (.zero, .zero) }
            var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
            for child in scene.rootNode.childNodes where child !== camera && child !== markers && child !== saved {
                let (a, b) = child.boundingBox
                if a.x > b.x { continue }
                let p = child.simdConvertPosition(SIMD3(a.x, a.y, a.z), to: nil), q = child.simdConvertPosition(SIMD3(b.x, b.y, b.z), to: nil)
                lo = simd_min(lo, simd_min(p, q)); hi = simd_max(hi, simd_max(p, q))
            }
            return lo.x > hi.x ? (.zero, .zero) : (lo, hi)
        }

        /// Puts the camera in the starting spot for the mode.
        func apply(_ mode: ViewMode, keepCamera: Bool = false) {
            guard let view, let scene = view.scene else { return }
            if camera.parent !== scene.rootNode { camera.removeFromParentNode(); scene.rootNode.addChildNode(camera) }
            let (lo, hi) = bounds
            let center = (lo + hi) / 2
            let radius = max(simd_length(hi - lo) / 2, 0.3)
            look.isEnabled = mode == .inside
            zoom.isEnabled = mode == .inside
            if mode == .inside {
                view.allowsCameraControl = false
                camera.camera?.fieldOfView = 75
                if !keepCamera {
                    yaw = 0; pitch = 0
                    camera.simdPosition = SIMD3(center.x, parent.floorY + 1.5, center.z)
                }
                updateOrientation()
            } else {
                camera.camera?.fieldOfView = 50
                camera.simdPosition = center + SIMD3(radius * 0.9, radius * 1.1, radius * 0.9)
                camera.simdLook(at: center)
                view.allowsCameraControl = true
                view.defaultCameraController.interactionMode = .orbitTurntable
                view.defaultCameraController.target = SCNVector3(center.x, center.y, center.z)
            }
            view.pointOfView = camera
        }

        private func updateOrientation() {
            camera.simdOrientation = simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)) * simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0))
        }

        /// Plan G1: the camera as it is shown now, in the model's stored coordinates (see `modelPoint`). Main thread.
        func reportPose(_ request: ViewPoseRequest) {
            guard let view, let scene = view.scene else { return }
            let pov = view.pointOfView ?? camera
            let shown = pov.presentation
            let root = scene.rootNode
            let position: SIMD3<Float> = root.simdConvertPosition(shown.simdWorldPosition, from: nil)
            let orientation: simd_quatf = root.simdWorldOrientation.inverse * shown.simdWorldOrientation
            let fov = Float(pov.camera?.fieldOfView ?? 60)
            request.onPose(CameraPose(position: position, orientation: orientation, fov: fov))
        }

        @objc func looked(_ g: UIPanGestureRecognizer) {
            guard let view else { return }
            let t = g.translation(in: view)
            g.setTranslation(.zero, in: view)
            let fov = Float(camera.camera?.fieldOfView ?? 75)
            let k = fov / 75 * 0.005
            yaw += Float(t.x) * k
            pitch = max(-1.4, min(1.4, pitch + Float(t.y) * k))
            updateOrientation()
        }

        @objc func zoomed(_ g: UIPinchGestureRecognizer) {
            guard let cam = camera.camera else { return }
            cam.fieldOfView = max(25, min(100, cam.fieldOfView / g.scale))
            g.scale = 1
        }

        // MARK: Per frame: walking and dollhouse walls

        func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
            let dt = Float(lastTime == 0 ? 0 : min(0.1, time - lastTime))
            lastTime = time
            let mode = parent.mode, move = parent.move, lift = parent.lift
            if mode == .inside && (simd_length(move) > 0.05 || lift != 0) {
                let forward = SIMD3<Float>(-sin(yaw), 0, -cos(yaw)), right = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
                camera.simdPosition += (forward * move.y + right * move.x) * 1.4 * dt + SIMD3(0, lift * 0.9 * dt, 0)
            }
            guard let scene = renderer.scene, let pov = renderer.pointOfView else { return }
            let eye = pov.presentation.simdWorldPosition
            for case let wall as WallNode in scene.rootNode.childNodes {
                let hide = mode == .outside && simd_dot(eye - wall.center, wall.outward) > 0
                if wall.isHidden != hide { wall.isHidden = hide }
            }
        }

        // MARK: Measuring

        func reset() {
            guard !points.isEmpty || markers.parent != nil else { return }
            points.removeAll()
            markers.childNodes.forEach { $0.removeFromParentNode() }
            markers.removeFromParentNode()
        }

        /// True for the viewer's own markers, lines and labels.
        private func isOverlay(_ node: SCNNode) -> Bool {
            var n: SCNNode? = node
            while let cur = n {
                if cur === markers || cur === saved { return true }
                n = cur.parent
            }
            return false
        }

        /// A hit's position in the model's stored coordinates. Every scene the viewer shows keeps its model under
        /// the scene's root node, and the viewer never moves, scales or re-centres the root or the model: it only
        /// moves its own camera (`apply`, `focus`, the per-frame walk). So root coordinates are the coordinates of
        /// `mesh.bin` / `textured.bin` / the plan meshes / `model.usdz`, and points saved in them line up again
        /// when the scan is reopened. The conversion from world space is kept explicit in case that ever changes.
        private func modelPoint(_ world: SCNVector3, in scene: SCNScene) -> SIMD3<Float> {
            let w = SIMD3<Float>(world.x, world.y, world.z)
            return scene.rootNode.simdConvertPosition(w, from: nil)
        }

        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard parent.measuring, let view, let scene = view.scene else { return }
            let options: [SCNHitTestOption: Any] = [.searchMode: SCNHitTestSearchMode.closest.rawValue,
                                                    .categoryBitMask: ~Self.overlayMask]
            let hits = view.hitTest(g.location(in: view), options: options)
            guard let hit = hits.first(where: { !isOverlay($0.node) }) else { return }
            let m = modelPoint(hit.worldCoordinates, in: scene)
            if parent.heightMode {
                let n = hit.worldNormal
                measureHeight(at: m, normal: SIMD3<Float>(n.x, n.y, n.z), in: scene)
                return
            }
            if markers.parent == nil { scene.rootNode.addChildNode(markers) }
            if points.count == 2 { reset(); scene.rootNode.addChildNode(markers) }
            let p = SCNVector3(m.x, m.y, m.z)
            points.append(p)
            markers.addChildNode(dot(at: m, radius: markerSize(), colour: .systemYellow))
            if points.count == 2 {
                let a = points[0], b = points[1]
                let pa = SIMD3<Float>(a.x, a.y, a.z), pb = SIMD3<Float>(b.x, b.y, b.z)
                markers.addChildNode(line(pa, pb, colour: .systemYellow))
                parent.onMeasure(simd_distance(pa, pb))
                parent.onEvent?(.distance(pa, pb))
            } else {
                parent.onMeasure(nil)
                parent.onEvent?(.firstPoint)
            }
        }

        // MARK: Height

        /// Floor-to-ceiling height through `p` (model coordinates; +Y is up, as in ARKit and the inside view's
        /// walking, which turns about Y and starts 1.5 m above the floor height).
        /// A near-horizontal surface you look down on is the floor itself, one you look up at is the ceiling;
        /// otherwise (a wall, say) rays go both up and down.
        private func measureHeight(at p: SIMD3<Float>, normal: SIMD3<Float>, in scene: SCNScene) {
            reset()
            scene.rootNode.addChildNode(markers)
            if let h = parent.planCeiling, h > 0 {
                // Room scan: the plan's floor is at Y = 0 and its ceiling height applies everywhere in the room.
                let floorPoint = SIMD3<Float>(p.x, 0, p.z)
                let ceilingPoint = SIMD3<Float>(p.x, h, p.z)
                let size = markerSize()
                markers.addChildNode(dot(at: floorPoint, radius: size, colour: .systemYellow))
                markers.addChildNode(dot(at: ceilingPoint, radius: size, colour: .systemYellow))
                markers.addChildNode(line(floorPoint, ceilingPoint, colour: .systemYellow))
                parent.onMeasure(nil)
                parent.onEvent?(.heightFromPlan(floor: floorPoint, ceiling: ceilingPoint))
                return
            }
            let (lo, hi) = bounds
            let eps: Float = 0.02
            let upStep = SIMD3<Float>(0, eps, 0)
            let nLength = simd_length(normal)
            let flat = nLength > 0 && abs(normal.y / nLength) > 0.7
            let eyeNode = view?.pointOfView ?? camera
            let eyeY = scene.rootNode.simdConvertPosition(eyeNode.presentation.simdWorldPosition, from: nil).y
            let isFloor = flat && eyeY > p.y
            let isCeiling = flat && eyeY <= p.y
            let below: SIMD3<Float>? = isFloor ? p : cast(from: p - upStep, toY: lo.y - 1, in: scene)
            let above: SIMD3<Float>? = isCeiling ? p : cast(from: p + upStep, toY: hi.y + 1, in: scene)
            let size = markerSize()
            guard let floorPoint = below, let ceilingPoint = above else {
                markers.addChildNode(dot(at: p, radius: size, colour: .systemYellow))
                parent.onMeasure(nil)
                parent.onEvent?(.heightMissing(ceiling: above == nil, floor: below == nil))
                return
            }
            markers.addChildNode(dot(at: floorPoint, radius: size, colour: .systemYellow))
            markers.addChildNode(dot(at: ceilingPoint, radius: size, colour: .systemYellow))
            markers.addChildNode(line(floorPoint, ceilingPoint, colour: .systemYellow))
            parent.onMeasure(nil)
            parent.onEvent?(.height(floor: floorPoint, ceiling: ceilingPoint))
        }

        /// The nearest surface hit by a vertical segment from `start` to height `y` (model coordinates), ignoring
        /// steep faces (wall noise right beside the start) and the viewer's own markers. Nil when nothing is hit.
        private func cast(from start: SIMD3<Float>, toY y: Float, in scene: SCNScene) -> SIMD3<Float>? {
            let root = scene.rootNode
            let end = SIMD3<Float>(start.x, y, start.z)
            let options: [String: Any] = [
                SCNHitTestOption.searchMode.rawValue: SCNHitTestSearchMode.all.rawValue,
                SCNHitTestOption.backFaceCulling.rawValue: false,
                SCNHitTestOption.categoryBitMask.rawValue: ~Self.overlayMask
            ]
            // hitTestWithSegment takes the end points in the receiver's (root's) coordinates.
            let hits = root.hitTestWithSegment(from: SCNVector3(start.x, start.y, start.z),
                                               to: SCNVector3(end.x, end.y, end.z), options: options)
            var best: SIMD3<Float>?
            var bestDistance = Float.greatestFiniteMagnitude
            for h in hits where !isOverlay(h.node) {
                let n = h.worldNormal
                let normal = SIMD3<Float>(n.x, n.y, n.z)
                let len = simd_length(normal)
                if len > 0 && abs(normal.y / len) < 0.35 { continue }
                let q = modelPoint(h.worldCoordinates, in: scene)
                let d = abs(q.y - start.y)
                if d < bestDistance { bestDistance = d; best = q }
            }
            guard let found = best else { return nil }
            // Straight above or below the tapped point.
            return SIMD3<Float>(start.x, found.y, start.z)
        }

        // MARK: Drawing

        private func dot(at p: SIMD3<Float>, radius: Float, colour: UIColor) -> SCNNode {
            let node = SCNNode(geometry: SCNSphere(radius: CGFloat(radius)))
            node.geometry?.firstMaterial?.diffuse.contents = colour
            node.geometry?.firstMaterial?.lightingModel = .constant
            node.simdPosition = p
            node.categoryBitMask = Self.overlayMask
            return node
        }

        private func line(_ a: SIMD3<Float>, _ b: SIMD3<Float>, colour: UIColor) -> SCNNode {
            let src = SCNGeometrySource(vertices: [SCNVector3(a.x, a.y, a.z), SCNVector3(b.x, b.y, b.z)])
            let el = SCNGeometryElement(indices: [UInt16(0), 1], primitiveType: .line)
            let g = SCNGeometry(sources: [src], elements: [el])
            g.firstMaterial?.diffuse.contents = colour
            g.firstMaterial?.lightingModel = .constant
            g.firstMaterial?.readsFromDepthBuffer = false
            let node = SCNNode(geometry: g)
            node.categoryBitMask = Self.overlayMask
            return node
        }

        /// A small text label that always faces the camera and draws over the model.
        private func label(_ text: String, at p: SIMD3<Float>, height: Float, colour: UIColor) -> SCNNode {
            let t = SCNText(string: text, extrusionDepth: 0)
            t.font = UIFont.systemFont(ofSize: 10, weight: .semibold)
            t.flatness = 0.3
            let mat = SCNMaterial()
            mat.diffuse.contents = colour
            mat.lightingModel = .constant
            mat.isDoubleSided = true
            mat.readsFromDepthBuffer = false
            mat.writesToDepthBuffer = false
            t.materials = [mat]
            let node = SCNNode(geometry: t)
            let (lo, hi) = t.boundingBox
            let cx = (lo.x + hi.x) / 2
            let cy = (lo.y + hi.y) / 2
            node.pivot = SCNMatrix4MakeTranslation(cx, cy, 0)
            node.renderingOrder = 101
            node.categoryBitMask = Self.overlayMask

            let back = SCNPlane(width: CGFloat(hi.x - lo.x + 4), height: CGFloat(hi.y - lo.y + 2))
            back.cornerRadius = 2
            let backMat = SCNMaterial()
            backMat.diffuse.contents = UIColor(white: 0, alpha: 0.6)
            backMat.lightingModel = .constant
            backMat.isDoubleSided = true
            backMat.readsFromDepthBuffer = false
            backMat.writesToDepthBuffer = false
            back.materials = [backMat]
            let backNode = SCNNode(geometry: back)
            backNode.position = SCNVector3(cx, cy, -0.1)
            backNode.renderingOrder = 100
            backNode.categoryBitMask = Self.overlayMask
            node.addChildNode(backNode)

            let scale: Float = height / 10
            node.simdScale = SIMD3<Float>(repeating: scale)
            node.simdPosition = p + SIMD3<Float>(0, height, 0)
            node.constraints = [SCNBillboardConstraint()]
            return node
        }

        /// Redraws the saved measurements (`parent.overlays`). Main thread.
        func drawOverlays() {
            saved.childNodes.forEach { $0.removeFromParentNode() }
            guard let scene = view?.scene, !parent.overlays.isEmpty else {
                saved.removeFromParentNode()
                return
            }
            if saved.parent !== scene.rootNode {
                saved.removeFromParentNode()
                scene.rootNode.addChildNode(saved)
            }
            let size = markerSize()
            for o in parent.overlays {
                let colour: UIColor = o.highlighted ? .systemOrange : .systemTeal
                saved.addChildNode(dot(at: o.a, radius: size * 0.8, colour: colour))
                saved.addChildNode(dot(at: o.b, radius: size * 0.8, colour: colour))
                saved.addChildNode(line(o.a, o.b, colour: colour))
                let mid: SIMD3<Float> = (o.a + o.b) / 2
                saved.addChildNode(label(o.text, at: mid, height: size * 3.5, colour: o.highlighted ? .systemOrange : .white))
            }
        }

        /// Turns the camera toward a measurement (inside: look at it from where you stand; outside: orbit
        /// around its middle from the current direction, close enough to see it whole).
        func focus(on f: MeasureFocus) {
            guard let view else { return }
            let mid: SIMD3<Float> = (f.a + f.b) / 2
            if parent.mode == .inside {
                let d: SIMD3<Float> = mid - camera.simdPosition
                let flat = sqrt(d.x * d.x + d.z * d.z)
                if flat < 1e-4 && abs(d.y) < 1e-4 { return }
                yaw = atan2(-d.x, -d.z)
                pitch = max(-1.4, min(1.4, atan2(d.y, flat)))
                updateOrientation()
                return
            }
            let span = simd_distance(f.a, f.b)
            let distance = max(span * 1.4, 0.6)
            let pov = view.pointOfView ?? camera
            var dir: SIMD3<Float> = pov.presentation.simdWorldPosition - mid
            if simd_length(dir) < 1e-3 { dir = SIMD3<Float>(1, 1, 1) }
            dir = simd_normalize(dir)
            camera.simdPosition = mid + dir * distance
            camera.simdLook(at: mid)
            view.defaultCameraController.target = SCNVector3(mid.x, mid.y, mid.z)
            view.pointOfView = camera
        }

        private func markerSize() -> Float {
            let (lo, hi) = bounds
            let size = max(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z)
            return max(0.005, min(0.03, size / 200))
        }
    }
}

/// On-screen joystick for walking in the inside view.
struct Joystick: View {
    @Binding var value: SIMD2<Float>
    @State private var knob: CGSize = .zero
    private let radius: CGFloat = 46

    var body: some View {
        ZStack {
            Circle().fill(.ultraThinMaterial).frame(width: radius * 2, height: radius * 2)
            Circle().fill(Color.white.opacity(0.85)).frame(width: 40, height: 40).offset(knob)
        }
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { g in
                var v = g.translation
                let len = sqrt(v.width * v.width + v.height * v.height)
                if len > radius { v = CGSize(width: v.width / len * radius, height: v.height / len * radius) }
                knob = v
                value = SIMD2(Float(v.width / radius), Float(-v.height / radius))
            }
            .onEnded { _ in
                withAnimation(.spring(duration: 0.2)) { knob = .zero }
                value = .zero
            })
    }
}

/// Vertical stick for rising and sinking in the inside view: push the knob up to rise, down to sink.
/// Speed follows how far you push. Uses the same drag handling as the joystick so both directions behave alike.
struct LiftStick: View {
    @Binding var value: Float
    @State private var knob: CGFloat = 0
    private let travel: CGFloat = 46

    var body: some View {
        ZStack {
            Capsule().fill(.ultraThinMaterial).frame(width: 56, height: travel * 2 + 40)
            VStack {
                Image(systemName: "chevron.up")
                Spacer()
                Image(systemName: "chevron.down")
            }
            .font(.caption.bold()).foregroundStyle(.white.opacity(0.7))
            .frame(height: travel * 2 + 24)
            Circle().fill(Color.white.opacity(0.85)).frame(width: 40, height: 40)
                .overlay(Image(systemName: "arrow.up.and.down").font(.caption.bold()).foregroundStyle(.black))
                .offset(y: knob)
        }
        .contentShape(Capsule())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { g in
                let y = max(-travel, min(travel, g.translation.height))
                knob = y
                value = Float(-y / travel)
            }
            .onEnded { _ in
                withAnimation(.spring(duration: 0.2)) { knob = 0 }
                value = 0
            })
    }
}

/// Press-and-hold button for rising or sinking in the inside view.
struct HoldButton: View {
    var systemImage: String
    var onChange: (Bool) -> Void
    @State private var pressed = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.title2.bold())
            .frame(width: 56, height: 56)
            .background(pressed ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.ultraThinMaterial), in: Circle())
            .foregroundStyle(pressed ? .black : .white)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !pressed { pressed = true; onChange(true) } }
                .onEnded { _ in pressed = false; onChange(false) })
    }
}
