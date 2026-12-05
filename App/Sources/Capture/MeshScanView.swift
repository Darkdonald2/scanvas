import SwiftUI
import RealityKit
import SceneKit

private struct ARViewContainer: UIViewRepresentable {
    let arView: ARView
    func makeUIView(context: Context) -> ARView { arView }
    func updateUIView(_ uiView: ARView, context: Context) {}
}

/// Scans spaces of any size as a LiDAR mesh (whole floors, warehouses, outdoor areas).
struct MeshScanView: View {
    @EnvironmentObject private var store: ProjectStore
    @StateObject private var scanner = MeshScanner()
    @Environment(\.dismiss) private var dismiss
    @AppStorage("captureColour") private var captureColour = true
    @AppStorage("smoothMesh") private var smoothMesh = true
    @AppStorage("lockExposure") private var lockExposure = true
    @AppStorage("captureWarnings") private var captureWarnings = true
    @AppStorage("coverageView") private var coverageView = true
    @AppStorage("fillHoles") private var fillHoles = true
    @AppStorage("resumableProcessing") private var resumableProcessing = true
    /// Plan E2: processing runs in the shared center, so it carries on (and can be continued) if this screen goes.
    @ObservedObject private var center = ProcessingCenter.shared
    @Environment(\.scenePhase) private var scenePhase
    /// The eye button: coverage colours on or off for this scan (plan A4).
    @State private var coverageOn = true
    @State private var showLegend = false
    @State private var legendShownAtStart = false
    @State private var legendTask: DispatchWorkItem?
    @State private var saving = false
    @State private var status = ""
    @State private var errorMessage: String?
    @State private var progress: Double = 0
    @State private var project = ScanProject(name: "", kind: .space)
    // Finish check (plan A5). Main queue only.
    @State private var checking = false
    @State private var checkShares: CoverageShares?
    @State private var checkRun = 0
    @State private var showFinishCheck = false
    @State private var finishAfterSheet = false
    @State private var checksShown = 0
    @State private var keptScanning = 0
    var onSaved: (ScanProject) -> Void

    var body: some View {
        ZStack {
            ARViewContainer(arView: scanner.arView).ignoresSafeArea()

            VStack(spacing: 10) {
                HStack {
                    Button("Cancel") { cancelTapped() }
                        .buttonStyle(.bordered).tint(.white)
                    if scanner.coverageOverlay != nil && !saving {
                        Button { toggleCoverage() } label: {
                            Image(systemName: coverageOn ? "eye.fill" : "eye.slash")
                        }
                        .buttonStyle(.bordered).tint(coverageOn ? .green : .white)
                        .accessibilityLabel(coverageOn ? "Hide coverage colours" : "Show coverage colours")
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(scanner.triangleCount.formatted()) triangles").font(.footnote.monospacedDigit().weight(.semibold))
                        Text(timeText).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        if scanner.raw != nil {
                            Text("Raw · \(scanner.rawFrames) photos · \(ByteCountFormatter.string(fromByteCount: scanner.rawBytes, countStyle: .file))")
                                .font(.caption2.monospacedDigit()).foregroundStyle(.green)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
                RawStatusBadge(scanner: scanner)
                if captureWarnings {
                    CaptureWarningBanner(scanner: scanner)
                } else {
                    if scanner.tooFast {
                        Label("Slow down", systemImage: "tortoise.fill").font(.title3.bold())
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(.red.opacity(0.9), in: Capsule())
                            .transition(.scale.combined(with: .opacity))
                    }
                    if let msg = scanner.trackingMessage {
                        Text(msg).font(.callout.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.orange.opacity(0.85), in: Capsule())
                    }
                }
                Spacer()
                if showLegend && coverageOn && !saving {
                    CoverageLegend().transition(.opacity)
                }
                if !saving {
                    Text("Walk slowly and sweep walls, floor and ceiling. LiDAR reaches about 5 m, so keep moving through large spaces.")
                        .font(.footnote).multilineTextAlignment(.center)
                        .padding(10).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    Button { finishTapped() } label: {
                        Label(checking ? "Checking coverage…" : "Finish scan", systemImage: "stop.circle.fill").frame(maxWidth: 280)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(scanner.triangleCount == 0 || checking)
                }
            }
            .padding()

            if saving {
                VStack(spacing: 12) {
                    Text("Processing scan").font(.headline)
                    ProgressView(value: center.activity[project.id]?.progress ?? progress).frame(width: 220)
                    Text(center.activity[project.id]?.status ?? status).font(.callout).multilineTextAlignment(.center)
                    Text(leaveNote).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    StudioSendBanner(projectID: project.id, onPage: false)
                }
                .padding(24).frame(maxWidth: 340)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .onAppear {
            scanner.captureColour = captureColour
            scanner.lockExposure = lockExposure
            scanner.captureWarnings = captureWarnings
            project.name = store.nextName(for: .space)
            if RawRecorder.enabled {
                // Raw capture: the computer does the photo texturing, so the phone only colours its preview.
                scanner.raw = try? RawRecorder(folder: ProjectStore.folder(for: project.id).appendingPathComponent(RawRecorder.folderName, isDirectory: true))
            }
            if captureColour && scanner.raw == nil {
                let photos = ProjectStore.folder(for: project.id).appendingPathComponent(ProjectFile.keyframes, isDirectory: true)
                try? FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
                scanner.photoDirectory = photos
            }
            // Coverage view (plan A4): only when photos are being taken (on-phone or raw); otherwise the coverage
            // model stays empty and there would be nothing to colour.
            if coverageView && (scanner.raw != nil || scanner.photoDirectory != nil) {
                scanner.enableCoverageOverlay()
            }
            scanner.start()
        }
        .onDisappear { legendTask?.cancel(); scanner.stop() }
        .onChange(of: scanner.rawState) { _, state in
            // The legend shows when photos start being recorded, which is when colours start appearing.
            if state == .recording && !legendShownAtStart && scanner.coverageOverlay != nil {
                legendShownAtStart = true
                flashLegend()
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showLegend)
        .animation(.easeInOut(duration: 0.2), value: scanner.tooFast)
        .onChange(of: scanner.tooFast) { _, fast in
            if fast && !captureWarnings { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
        }
        .onChange(of: scanner.captureWarning) { _, warning in
            if warning == .tooFast { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
        }
        .sheet(isPresented: $showFinishCheck, onDismiss: { finishCheckDismissed() }) {
            FinishCheckSheet(shares: checkShares,
                             onKeepScanning: { finishAfterSheet = false; showFinishCheck = false },
                             onFinish: { finishAfterSheet = true; showFinishCheck = false })
        }
        .onChange(of: center.outcomes[project.id]) { _, outcome in processingEnded(outcome) }
        .onChange(of: scenePhase) { _, phase in
            // Back in front after processing stopped in the background: carry on from the last finished step.
            if phase == .active { continueIfStopped() }
        }
        .alert("Could not save", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
    }

    private func cancelTapped() {
        scanner.stop()
        center.requestStop(project.id)
        try? FileManager.default.removeItem(at: ProjectStore.folder(for: project.id))
        // Processing may already have listed the scan (plan E2).
        if saving { store.reload() }
        dismiss()
    }

    private func toggleCoverage() {
        coverageOn.toggle()
        scanner.coverageOverlay?.visible = coverageOn
        if coverageOn {
            flashLegend()
        } else {
            legendTask?.cancel()
            showLegend = false
        }
    }

    /// Shows the coverage legend for a few seconds.
    private func flashLegend() {
        legendTask?.cancel()
        showLegend = true
        let task = DispatchWorkItem { showLegend = false }
        legendTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + CoverageOverlayLimits.legendSeconds, execute: task)
    }

    private var timeText: String {
        let s = Int(scanner.elapsed)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Finish check (plan A5)
    //
    // Today's Finish (`finish()`) collects the mesh on the main queue while the AR session is still running, then
    // calls `scanner.stop()` (pauses the session) and processes in the background. The check runs before any of
    // that: it copies the current mesh anchors (main queue, cheap), sums the coverage by face area on a background
    // queue, and only then either finishes as before or shows the sheet. The session keeps running throughout, so
    // "Keep scanning" just closes the sheet. If the sum takes longer than `FinishCheckLimits.waitSeconds` the sheet
    // opens without numbers and Finish works at once.

    private func finishTapped() {
        guard !checking, !saving else { return }
        if let raw = scanner.raw, raw.frameCount == 0 {
            errorMessage = String(localized: "No raw photos have been recorded yet. Keep scanning until the green Recording label shows, then tap Finish again.")
            return
        }
        // Skipped (Finish as before) when the coverage view is off in Settings, no photos are taken, or the
        // coverage model is still empty.
        let photos = scanner.raw != nil || scanner.photoDirectory != nil
        guard coverageView && photos && scanner.coverage.cellCount > 0 else {
            finish()
            return
        }
        checking = true
        checkShares = nil
        checkRun += 1
        let run = checkRun
        let anchors = scanner.currentMeshAnchors()
        let coverage = scanner.coverage
        Task.detached(priority: .userInitiated) {
            var shares = CoverageShares()
            for anchor in anchors {
                let piece = MeshScanner.meshData(from: anchor)
                FinishCheck.add(vertices: piece.positions, faces: piece.indices, coverage: coverage, to: &shares)
            }
            let result = shares
            await MainActor.run { checkDone(run, result) }
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(FinishCheckLimits.waitSeconds * 1_000_000_000))
            // Still summing: open the sheet now, without numbers, so Finish never waits on the check.
            guard checking, run == checkRun, !showFinishCheck, scanner.isScanning else { return }
            presentFinishCheck()
        }
    }

    private func presentFinishCheck() {
        checksShown += 1
        showFinishCheck = true
    }

    private func checkDone(_ run: Int, _ shares: CoverageShares) {
        // Ignore a result the user has already moved past (Keep scanning, Finish, Cancel).
        guard run == checkRun, checking, scanner.isScanning else { return }
        checking = false
        checkShares = shares
        if showFinishCheck { return }          // the sheet is open: it now shows the numbers
        if shares.isGood {
            finishAfterCheck()
        } else {
            presentFinishCheck()
        }
    }

    private func finishCheckDismissed() {
        if finishAfterSheet {
            finishAfterSheet = false
            finishAfterCheck()
        } else {
            // "Keep scanning" or swiped away: the scan never stopped, so there is nothing to restart.
            keptScanning += 1
            checking = false
            checkRun += 1
        }
    }

    private func finishAfterCheck() {
        scanner.finishCheckNote = FinishCheck.note(shares: checkShares, stillChecking: checking,
                                                   sheets: checksShown, keptScanning: keptScanning)
        checking = false
        checkRun += 1
        finish()
    }

    private func finish() {
        saving = true
        status = String(localized: "Collecting mesh…")
        let collected = scanner.collectMesh()
        if collected.isEmpty {
            saving = false
            errorMessage = String(localized: "No mesh was captured yet. Keep scanning for a few seconds, then tap Finish again.")
            return
        }
        if let raw = scanner.raw, raw.frameCount == 0 {
            saving = false
            errorMessage = String(localized: "No raw photos have been recorded yet. Keep scanning until the green Recording label shows, then tap Finish again.")
            return
        }
        scanner.stop()
        // Plan E2: asked once, the first time a Space scan is finished, so "<scan> is ready" can be shown later.
        Notifier.askOnce()
        status = String(localized: "Processing…")
        center.finishSpaceScan(project, collected: collected, scanner: scanner,
                               smooth: smoothMesh, colour: captureColour, fillHoles: fillHoles)
        // Plan G2: look for Studio ("Send now", or automatic sending). Never waits.
        if scanner.raw != nil { StudioAutoSend.shared.scanFinished(project) }
    }

    // MARK: Processing (plan E2)

    private var leaveNote: String {
        if center.outcomes[project.id] == .stopped {
            return String(localized: "Paused while Scanvas was in the background. It continues when the app is open.")
        }
        guard resumableProcessing else { return String(localized: "Keep the app open.") }
        return String(localized: "You can leave the app. Processing continues if iOS allows it; otherwise it resumes when you open the scan.")
    }

    /// Main thread.
    private func processingEnded(_ outcome: ProcessingCenter.Outcome?) {
        guard saving, let outcome else { return }
        switch outcome {
        case .done:
            store.reload()
            let saved = store.project(project.id) ?? project
            saving = false
            onSaved(saved)
            dismiss()
        case .failed(let message):
            saving = false
            errorMessage = message
        case .stopped:
            continueIfStopped()
        }
    }

    private func continueIfStopped() {
        guard saving, scenePhase == .active, center.outcomes[project.id] == .stopped, !center.isRunning(project.id) else { return }
        if !center.resume(project.id) {
            saving = false
            errorMessage = String(localized: "Processing stopped and could not be continued. Open the scan from the home screen to see why.")
        }
    }
}

/// Capture warnings on the Space scan screen: one banner at a time, tracking problems first, then
/// "Move more slowly", then distance ("Move closer", "Too close"), then "Too dark for good photos" (with a torch
/// switch, which stays on screen while the torch is on). Same capsule style as the 360 guide.
struct CaptureWarningBanner: View {
    @ObservedObject var scanner: MeshScanner

    var body: some View {
        Group {
            if let msg = scanner.trackingMessage {
                banner(msg, symbol: "exclamationmark.triangle.fill", colour: .orange)
            } else if let warning = scanner.captureWarning {
                HStack(spacing: 8) {
                    banner(warning.message, symbol: warning.symbol, colour: warning == .tooFast ? .red : .orange)
                    if warning == .tooDark && Torch.isAvailable { torch }
                }
            }
            // Once on, the switch stays reachable after the "Too dark" banner has gone (or a higher one shows).
            if scanner.torchOn && !darkBannerShown { torch }
        }
        .animation(.easeInOut(duration: 0.2), value: scanner.captureWarning)
        .animation(.easeInOut(duration: 0.2), value: scanner.trackingMessage)
    }

    private var darkBannerShown: Bool { scanner.trackingMessage == nil && scanner.captureWarning == .tooDark }

    private var torch: some View {
        TorchButton(on: scanner.torchOn) { scanner.setTorch(!scanner.torchOn) }
    }

    private func banner(_ text: String, symbol: String, colour: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.callout.weight(.semibold)).multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(colour.opacity(0.9), in: Capsule())
            .transition(.opacity)
    }
}

/// Tells the user what photo recording is doing: getting ready, recording, or paused. With raw capture on it
/// follows the raw photos; otherwise the phone's own keyframe photos (Space and Pipes, when photo textures are on).
struct RawStatusBadge: View {
    @ObservedObject var scanner: MeshScanner

    private var photos: String { scanner.raw != nil ? String(localized: "raw photos") : String(localized: "photos") }
    private var pausedText: String {
        if scanner.raw != nil { return String(localized: "Raw photos paused. Move slowly until tracking recovers.") }
        return String(localized: "Photos paused. Move slowly until tracking recovers.")
    }

    var body: some View {
        Group {
            switch scanner.rawState {
            case .off:
                EmptyView()
            case .gettingReady:
                HStack(spacing: 8) {
                    ProgressView().tint(.black)
                    Text("Getting ready: move the phone slowly")
                }
                .font(.callout.weight(.semibold)).foregroundStyle(.black)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.yellow.opacity(0.92), in: Capsule())
            case .recording:
                Label("Recording \(photos)", systemImage: "record.circle.fill")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.green.opacity(0.85), in: Capsule())
            case .paused:
                Label(pausedText, systemImage: "pause.circle.fill")
                    .font(.callout.weight(.semibold)).foregroundStyle(.black)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.orange.opacity(0.92), in: Capsule())
            }
        }
        .animation(.easeInOut(duration: 0.2), value: scanner.rawState)
        .onChange(of: scanner.rawState) { _, state in
            // A tap you can feel when recording starts, and a warning when it stops.
            if state == .recording { UINotificationFeedbackGenerator().notificationOccurred(.success) }
            if state == .paused { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
        }
    }
}
