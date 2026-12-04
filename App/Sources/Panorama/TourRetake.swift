import SwiftUI
import ImageIO

// Retaking or deleting one stop of a finished tour (opened from TourDetailView).

/// File changes for editing a tour's stops. Stop ids never change: their folders (Stops/NN) are named by id.
enum TourEditor {
    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// Where a retake's photos go until the new panorama has stitched (then it replaces Stops/NN).
    static func retakeFolder(id: Int, in folder: URL) -> URL {
        folder.appendingPathComponent(String(format: "%@/%02d-retake", ProjectFile.tourStops, id), isDirectory: true)
    }

    private static func stopFolder(id: Int, in folder: URL) -> URL {
        folder.appendingPathComponent(String(format: "%@/%02d", ProjectFile.tourStops, id), isDirectory: true)
    }

    private static func write(_ tour: Tour, to folder: URL) throws {
        let data = try JSONEncoder().encode(tour)
        try data.write(to: folder.appendingPathComponent(ProjectFile.tour), options: .atomic)
    }

    /// Removes stop `id` from tour.json and deletes its folder. Legs through it are joined so its neighbours stay
    /// linked along the walked path (`TourGraph.removeStop`); tours without legs keep none. Refuses to remove
    /// the last stop. Returns the tour as saved. Main thread is fine (a folder of about 30 photos).
    static func deleteStop(_ id: Int, folder: URL) throws -> Tour {
        guard var tour = Tour.load(folder) else { throw Failure(message: "The tour file couldn't be read.") }
        guard let index = tour.stops.firstIndex(where: { $0.id == id }) else { throw Failure(message: "That stop is no longer in the tour.") }
        guard tour.stops.count > 1 else {
            throw Failure(message: "A tour needs at least one stop. Delete the whole tour from the home screen instead.")
        }
        tour.stops.remove(at: index)
        if let legs = tour.legs {
            let graphLegs: [TourGraph.Leg] = legs.map { TourGraph.Leg(from: $0.from, to: $0.to, points: Tour.vectors($0.points)) }
            let repaired = TourGraph.removeStop(id, legs: graphLegs)
            tour.legs = repaired.map { TourLeg(from: $0.from, to: $0.to, points: Tour.arrays($0.points)) }
        }
        // The tour file first: if that fails, nothing is lost.
        try write(tour, to: folder)
        let fm = FileManager.default
        try? fm.removeItem(at: stopFolder(id: id, in: folder))
        try? fm.removeItem(at: retakeFolder(id: id, in: folder))
        return tour
    }

    /// Puts a retake in place: the stitched retake folder replaces Stops/NN, and the stop gets the new rotation
    /// and photo count. Its position (and the legs) are kept. If moving the folder fails, the old one is put back.
    static func applyRetake(id: Int, folder: URL, photos: Int, faced: Float) throws {
        guard var tour = Tour.load(folder) else { throw Failure(message: "The tour file couldn't be read.") }
        guard let index = tour.stops.firstIndex(where: { $0.id == id }) else { throw Failure(message: "That stop is no longer in the tour.") }
        let fm = FileManager.default
        let temp = retakeFolder(id: id, in: folder)
        let target = stopFolder(id: id, in: folder)
        let backup = folder.appendingPathComponent(String(format: "%@/%02d-old", ProjectFile.tourStops, id), isDirectory: true)
        try? fm.removeItem(at: backup)
        let hadOld = fm.fileExists(atPath: target.path)
        if hadOld { try fm.moveItem(at: target, to: backup) }
        do {
            try fm.moveItem(at: temp, to: target)
        } catch {
            if hadOld { try? fm.moveItem(at: backup, to: target) }
            throw error
        }
        let oldRotation = tour.stops[index].rotation
        tour.stops[index].rotation = TourGraph.retakeRotation(oldRotation: oldRotation, faced: faced)
        tour.stops[index].photos = photos
        tour.stops[index].stitched = true
        tour.stops[index].anchor = nil          // belonged to the original capture session
        do {
            try write(tour, to: folder)
        } catch {
            // Keep tour.json and the folder in step: put the old stop back.
            try? fm.removeItem(at: target)
            if hadOld { try? fm.moveItem(at: backup, to: target) }
            throw error
        }
        try? fm.removeItem(at: backup)
    }

    /// The panorama, decoded small (longest side `maxPixels`) to save memory.
    static func loadSmall(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// The middle of a stop's panorama (90° each way, the same crop as the tour's thumbnail): what lay at
    /// heading 0 in its session, which is what the person faces before a retake.
    static func centreView(of panorama: URL) -> UIImage? {
        guard let image = loadSmall(panorama, maxPixels: 2048) else { return nil }
        let w = image.width
        let h = image.height
        let rect = CGRect(x: w * 3 / 8, y: h / 4, width: w / 4, height: h / 2)
        guard let crop = image.cropping(to: rect) else { return nil }
        return UIImage(cgImage: crop)
    }

    /// Rewrites the tour's thumbnail from its first stitched stop (after that stop was deleted or retaken).
    static func refreshThumbnail(folder: URL) async {
        await Task.detached(priority: .utility) {
            guard let tour = Tour.load(folder), let stop = tour.stops.first(where: { $0.stitched }) else { return }
            let pano = folder.appendingPathComponent(stop.folderName, isDirectory: true).appendingPathComponent(TourStop.panoramaName)
            guard let image = TourEditor.loadSmall(pano, maxPixels: 2048) else { return }
            PanoramaBuilder.writeThumbnail(image, to: folder.appendingPathComponent(ProjectFile.thumbnail))
        }.value
    }

    /// Adds a line to the tour's processing.txt.
    static func log(_ line: String, folder: URL) {
        let url = folder.appendingPathComponent("processing.txt")
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        text += line + "\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Takes one stop's 360 again. A new AR session shares no coordinates with the tour, so the stop keeps its
/// position; only its photos, panorama and heading (`rotation`) change. The heading comes from the person
/// facing the way the old panorama's middle looks when they start (see `TourGraph.retakeRotation`).
/// Photos go into a temporary folder; the old stop is replaced only once the new panorama has stitched.
struct TourRetakeView: View {
    private enum Phase { case facing, capturing, building }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: PanoramaCaptureModel
    @State private var phase = Phase.facing
    @State private var quick = true
    @State private var reference: UIImage?
    @State private var referenceLoaded = false
    @State private var faced: Float = 0
    @State private var ending = false
    @State private var progress = 0.0
    @State private var step = "Stitching"
    @State private var failure: String?
    let folder: URL
    let stopID: Int
    let stopNumber: Int
    /// Called on the main thread before closing: true when the stop was replaced.
    var onFinished: (Bool) -> Void

    init(folder: URL, stopID: Int, stopNumber: Int, onFinished: @escaping (Bool) -> Void) {
        self.folder = folder
        self.stopID = stopID
        self.stopNumber = stopNumber
        self.onFinished = onFinished
        _model = StateObject(wrappedValue: PanoramaCaptureModel(folder: TourEditor.retakeFolder(id: stopID, in: folder)))
    }

    private var temp: URL { TourEditor.retakeFolder(id: stopID, in: folder) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if phase == .building {
                ProcessingView(progress: progress, title: step)
            } else {
                PanoARContainer(arView: model.arView).ignoresSafeArea()
                if phase == .capturing {
                    PanoGuide.Reticle(model: model)
                } else {
                    crosshair
                }
                VStack(spacing: 10) {
                    HStack {
                        Button("Cancel") { close(replaced: false) }.buttonStyle(.bordered).tint(.white)
                        Spacer()
                        Text(phase == .capturing ? "\(model.shotsTaken) of \(model.targets.count)" : "Retake stop \(stopNumber)")
                            .font(.footnote.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding()
                    HStack(spacing: 8) {
                        Text(message).font(.callout.weight(.semibold)).multilineTextAlignment(.center)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(warning ? AnyShapeStyle(.orange.opacity(0.9)) : AnyShapeStyle(.ultraThinMaterial),
                                        in: RoundedRectangle(cornerRadius: 14))
                        PanoGuide.TorchSwitch(model: model)
                    }
                    .padding(.horizontal)
                    if phase == .capturing {
                        HStack { SpotGuide(model: model); Spacer() }.padding(.horizontal)
                    } else {
                        referenceCard.padding(.horizontal)
                    }
                    Spacer()
                    controls.padding(.bottom, 30)
                }
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            try? FileManager.default.removeItem(at: temp)       // left over from an earlier retake that was cut short
            if let stop = Tour.load(folder)?.stops.first(where: { $0.id == stopID }) {
                quick = stop.photos <= 24                         // same kind of capture as before by default
            }
            loadReference()
            model.startIdle()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.stop()
        }
        .onChange(of: model.allDone) { _, done in
            if done && phase == .capturing { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { endCapture() } }
        }
        // One alert for both: a failure closes the retake (the old stop is untouched), a camera message doesn't.
        .alert("Retake", isPresented: Binding(get: { failure != nil || model.errorMessage != nil },
                                              set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) {
                if failure != nil {
                    failure = nil
                    close(replaced: false)
                }
            }
        } message: { Text(failure ?? model.errorMessage ?? "") }
    }

    private var warning: Bool {
        let usual: Bool = phase == .capturing ? (model.moved || model.tooFast) : !model.tracking
        return usual || PanoGuide.dark(model)
    }

    private var message: String {
        if phase == .capturing { return PanoGuide.message(model) }
        if PanoGuide.dark(model) { return PanoGuide.darkMessage }
        if !model.tracking { return "Move the phone around a little so it can work out where it is" }
        if reference == nil && referenceLoaded {
            return "Stand on the spot where stop \(stopNumber) was taken. Its old panorama couldn't be shown, so face the way you faced the first time."
        }
        return "Stand on the spot where stop \(stopNumber) was taken and point the phone so the cross sits on the same thing as the cross in the picture."
    }

    /// The old panorama's middle, with a cross on its centre, and the note that the position is kept.
    private var referenceCard: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                if let reference {
                    Image(uiImage: reference).resizable().scaledToFill()
                } else {
                    Color.black.opacity(0.4)
                    if !referenceLoaded { ProgressView() } else { Image(systemName: "photo").foregroundStyle(.secondary) }
                }
                Image(systemName: "plus").font(.system(size: 22, weight: .bold)).foregroundStyle(.yellow)
                    .shadow(color: .black, radius: 1)
            }
            .frame(width: 120, height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.5), lineWidth: 1))
            VStack(alignment: .leading, spacing: 6) {
                Text("Face this way").font(.footnote.weight(.semibold))
                Text("This sets which way the new 360 turns, so its arrows line up with the rest of the tour. The closer you match the picture, the better.")
                    .font(.caption2)
                Text("The stop keeps its position on the map from the original tour. Only its photos are replaced.")
                    .font(.caption2.weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var crosshair: some View {
        Image(systemName: "plus").font(.system(size: 34, weight: .bold)).foregroundStyle(.yellow)
            .shadow(color: .black, radius: 1)
            .allowsHitTesting(false)
    }

    @ViewBuilder private var controls: some View {
        if phase == .capturing {
            Button { endCapture() } label: { Label("Done with this spot", systemImage: "checkmark.circle.fill").frame(maxWidth: 240) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(model.shotsTaken < 8 || ending)
        } else {
            VStack(spacing: 12) {
                Picker("Photos per stop", selection: $quick) {
                    Text("Quick · 20 photos").tag(true)
                    Text("Best · 30 photos").tag(false)
                }
                .pickerStyle(.segmented).frame(maxWidth: 320)
                Button { start() } label: { Label("I'm facing this way, start", systemImage: "camera.fill").frame(maxWidth: 260) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!model.tracking)
            }
            .padding(.horizontal)
        }
    }

    private func loadReference() {
        let url = folder.appendingPathComponent(String(format: "%@/%02d", ProjectFile.tourStops, stopID), isDirectory: true)
            .appendingPathComponent(TourStop.panoramaName)
        Task.detached(priority: .userInitiated) {
            let image = TourEditor.centreView(of: url)
            await MainActor.run {
                reference = image
                referenceLoaded = true
            }
        }
    }

    private func start() {
        guard let heading = model.currentHeading() else {
            model.errorMessage = "Hold the phone upright, pointing at the view in the picture, then tap start."
            return
        }
        faced = Float(heading)
        try? FileManager.default.removeItem(at: temp)
        model.beginStop(folder: temp, targets: quick ? PanoramaCaptureModel.quickLayout() : PanoramaCaptureModel.layout())
        phase = .capturing
    }

    private func endCapture() {
        guard phase == .capturing, !ending else { return }
        ending = true
        Task { @MainActor in
            // Let the last photo finish saving.
            for _ in 0..<50 where model.isSaving { try? await Task.sleep(nanoseconds: 100_000_000) }
            let photos = model.savedShots
            _ = model.endStop()
            ending = false
            guard photos >= 4 else {
                try? FileManager.default.removeItem(at: temp)
                failure = "Too few photos were saved, so stop \(stopNumber) was left as it was."
                return
            }
            model.stop()
            phase = .building
            step = "Stitching"
            await stitchAndReplace(photos: photos)
        }
    }

    private func stitchAndReplace(photos: Int) async {
        let shots = temp
        let folder = folder
        let id = stopID
        do {
            let summary: String = try await Task.detached(priority: .userInitiated) {
                ProcessingMonitor.begin()
                defer { ProcessingMonitor.end() }
                // Same axes as every other stop (centreYaw 0), so "Stitch everything again" gives the same result.
                let (_, result) = try PanoramaBuilder.stitch(
                    shots: shots, to: shots.appendingPathComponent(TourStop.panoramaName),
                    width: PanoramaBuilder.tourWidth, centreYaw: 0, refine: true) { f, s in
                        Task { @MainActor in progress = f; step = s }
                    }
                return result.report.summary.replacingOccurrences(of: "\n", with: "; ")
            }.value
            try TourEditor.applyRetake(id: id, folder: folder, photos: photos, faced: faced)
            TourEditor.log("stop \(id): retaken \(Date().formatted()), position kept, \(summary)", folder: folder)
            if Tour.load(folder)?.stops.first(where: { $0.stitched })?.id == id {
                await TourEditor.refreshThumbnail(folder: folder)
            }
            close(replaced: true)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            failure = "The new 360 couldn't be used (\(error.localizedDescription)). Stop \(stopNumber) was left as it was."
        }
    }

    private func close(replaced: Bool) {
        model.stop()
        if !replaced { try? FileManager.default.removeItem(at: temp) }
        onFinished(replaced)
        dismiss()
    }
}
