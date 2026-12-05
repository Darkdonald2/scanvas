import SwiftUI
import UIKit
import simd

// Plan G1 on the scan pages: the saved views for a fly-through ("Add view" in the 3D viewer, `views.json`), the
// "Fly-through video" sheet, and the tour's "Make video" sheet.

/// Asks the 3D viewer for its camera pose; a new `token` repeats the request. `onPose` runs on the main thread.
struct ViewPoseRequest {
    var token: Int
    var onPose: (CameraPose) -> Void
}

/// The views saved for a scan's fly-through, in `views.json` next to the scan. Main thread only.
final class FlyViewList: ObservableObject {
    @Published private(set) var views: [FlyView] = []
    /// A short message shown over the viewer ("View 3 saved").
    @Published private(set) var notice: String?
    private var url: URL?
    private var noticeToken = 0

    func load(folder: URL) {
        let file = folder.appendingPathComponent(FlyViewFile.name)
        url = file
        let list = FlyViewFile.load(file)
        if list != views { views = list }
    }

    func add(_ pose: CameraPose) {
        views.append(FlyView(pose: pose))
        if save() { show(String(localized: "View \(views.count) saved for the fly-through video")) }
    }

    func delete(at offsets: IndexSet) {
        views.remove(atOffsets: offsets)
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        views.move(fromOffsets: source, toOffset: destination)
        save()
    }

    var poses: [CameraPose] { views.compactMap { $0.pose } }

    @discardableResult
    private func save() -> Bool {
        guard let url else { return false }
        do {
            if views.isEmpty {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            } else {
                try FlyViewFile.save(views, to: url)
            }
            return true
        } catch {
            show(String(localized: "Couldn't save the views: \(error.localizedDescription)"))
            return false
        }
    }

    private func show(_ text: String) {
        noticeToken += 1
        let token = noticeToken
        notice = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            guard let self, self.noticeToken == token else { return }
            self.notice = nil
        }
    }
}

// MARK: - Running a video

/// One video being made: progress, cancel, result. Main thread only; the work runs on a background queue.
final class VideoJob: ObservableObject {
    enum State: Equatable {
        case idle
        case running(Double)
        case done(URL)
        case failed(String)
    }

    @Published private(set) var state = State.idle
    @Published var sharing = false
    private var cancel: FlyCancel?
    private var observer: NSObjectProtocol?

    var running: Bool {
        if case .running = state { return true }
        return false
    }

    /// Starts `work` (background thread) unless a video is already being made.
    func start(_ work: @escaping (FlyCancel, @escaping (Double) -> Void) throws -> URL) {
        guard !running else { return }
        let flag = FlyCancel()
        cancel = flag
        state = .running(0)
        UIApplication.shared.isIdleTimerDisabled = true
        // The GPU can't be used in the background, so leaving the app stops the video.
        observer = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                          object: nil, queue: .main) { _ in flag.cancel() }
        let progress: (Double) -> Void = { [weak self] f in
            guard let self, self.running else { return }
            let rounded = (f * 100).rounded() / 100
            if self.state != .running(rounded) { self.state = .running(rounded) }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<URL, Error>
            do {
                result = .success(try work(flag, progress))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.finish(result, cancelled: flag.isCancelled)
            }
        }
    }

    private func finish(_ result: Result<URL, Error>, cancelled: Bool) {
        UIApplication.shared.isIdleTimerDisabled = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        cancel = nil
        switch result {
        case .success(let url):
            state = .done(url)
            sharing = true
        case .failure(let error):
            if let e = error as? FlyVideoError, case .cancelled = e {
                state = cancelled && UIApplication.shared.applicationState == .background
                    ? .failed(String(localized: "Stopped because the app went to the background. Keep Scanvas open while the video is made."))
                    : .idle
            } else {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func stop() { cancel?.cancel() }

    func clearError() {
        if case .failed = state { state = .idle }
    }

    deinit {
        cancel?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

/// The progress card shown over a video sheet while rendering.
private struct VideoProgressCard: View {
    @ObservedObject var job: VideoJob

    var body: some View {
        if case .running(let f) = job.state {
            ZStack {
                Color.black.opacity(0.45).ignoresSafeArea()
                VStack(spacing: 14) {
                    ProgressView(value: f).frame(maxWidth: 240)
                    Text("Making the video… \(Int(f * 100))%").font(.headline.monospacedDigit())
                    Text("Keep the app open.").font(.footnote).foregroundStyle(.secondary)
                    Button("Cancel", role: .cancel) { job.stop() }.buttonStyle(.bordered)
                }
                .padding(26)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }
}

/// Result rows shared by both video sheets: the finished file with Share, or the error.
private struct VideoResultSection: View {
    @ObservedObject var job: VideoJob

    var body: some View {
        switch job.state {
        case .done(let url):
            Section {
                Label(url.lastPathComponent, systemImage: "film")
                Button { job.sharing = true } label: { Label("Share / Save to Files", systemImage: "square.and.arrow.up") }
            } header: { Text("Video") } footer: {
                Text("Also saved in the Files app under On My iPhone › Scanvas › Exports.")
            }
        case .failed(let message):
            Section {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } header: { Text("Video") }
        default:
            EmptyView()
        }
    }
}

private extension VideoJob {
    var doneURL: URL? {
        if case .done(let url) = state { return url }
        return nil
    }
}

// MARK: - Space and Room scans

/// Per-segment time choices for the fly-through.
enum FlyPace: Double, CaseIterable, Identifiable {
    case short = 2
    case medium = 3
    case long = 5

    var id: Double { rawValue }
    var title: String {
        switch self {
        case .short: return String(localized: "Short")
        case .medium: return String(localized: "Medium")
        case .long: return String(localized: "Long")
        }
    }
}

/// The saved views (delete, reorder), the length and shape, and "Make video".
struct FlyThroughSheet: View {
    let project: ScanProject
    let folder: URL
    @ObservedObject var list: FlyViewList
    @Environment(\.dismiss) private var dismiss
    @StateObject private var job = VideoJob()
    @State private var pace = FlyPace.medium
    @State private var shape = FlyVideoShape.landscape

    private var poses: [CameraPose] { list.poses }

    var body: some View {
        NavigationStack {
            Form {
                VideoResultSection(job: job)
                Section {
                    if list.views.isEmpty {
                        Text("No views yet.").foregroundStyle(.secondary)
                    }
                    ForEach(Array(list.views.enumerated()), id: \.element.id) { index, view in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("View \(index + 1)")
                            if let added = view.added {
                                Text("Saved \(added.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { list.delete(at: $0) }
                    .onMove { list.move(from: $0, to: $1) }
                } header: { Text("Views, in order") } footer: {
                    Text("In the 3D view, walk or orbit to a spot and tap \(Image(systemName: "video.badge.plus")) to add it. The video glides smoothly through the views in this order. Swipe to delete; tap Edit to reorder.")
                }
                Section {
                    Picker("Length", selection: $pace) {
                        ForEach(FlyPace.allCases) { p in Text(p.title).tag(p) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Shape", selection: $shape) {
                        ForEach(FlyVideoShape.allCases) { s in Text(LocalizedStringKey(s.rawValue)).tag(s) }
                    }
                    if poses.count >= 2 {
                        let seconds = pace.rawValue * Double(poses.count - 1)
                        LabeledContent("Video length", value: "\(Int(seconds.rounded())) s")
                    }
                } header: { Text("Video") }
                Section {
                    Button { make() } label: { Label("Make video", systemImage: "film") }
                        .disabled(poses.count < 2 || job.running)
                } footer: {
                    if poses.count < 2 {
                        Text("A fly-through needs at least two views. Add \(2 - poses.count) more in the 3D view.")
                    } else {
                        Text("1080p, 30 frames a second, H.264 (.mp4). Rendering takes about as long as the video or a few times longer.")
                    }
                }
            }
            .navigationTitle("Fly-through video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(job.running) }
                ToolbarItem(placement: .primaryAction) { EditButton().disabled(list.views.isEmpty || job.running) }
            }
            .overlay { VideoProgressCard(job: job) }
            .interactiveDismissDisabled(job.running)
            .sheet(isPresented: $job.sharing) {
                if let url = job.doneURL { ShareSheet(items: [url]) }
            }
        }
    }

    private func make() {
        let poses = self.poses
        guard poses.count >= 2 else { return }
        let kind = project.kind, folder = self.folder, name = project.name
        let seconds = pace.rawValue, shape = self.shape
        job.start { cancel, progress in
            try ModelVideoMaker.make(kind: kind, folder: folder, name: name, views: poses, secondsPerSegment: seconds,
                                     shape: shape, cancel: cancel, progress: progress)
        }
    }
}

// MARK: - Tours

/// "Make video" for a tour: the stitched stops in the order they were taken.
struct TourVideoSheet: View {
    let project: ScanProject
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var job = VideoJob()
    @State private var shape = FlyVideoShape.landscape
    @State private var stopCount = 0

    private var seconds: Double {
        guard stopCount > 0 else { return 0 }
        if stopCount == 1 { return TourPanPlan.singleStopSeconds }
        let pans = Double(stopCount) * TourPanPlan.panSeconds
        let fades = Double(stopCount - 1) * TourPanPlan.fadeSeconds
        return pans + fades
    }

    var body: some View {
        NavigationStack {
            Form {
                VideoResultSection(job: job)
                Section {
                    LabeledContent("Stops", value: "\(stopCount)")
                    LabeledContent("Video length", value: "\(Int(seconds.rounded())) s")
                    Picker("Shape", selection: $shape) {
                        ForEach(FlyVideoShape.allCases) { s in Text(LocalizedStringKey(s.rawValue)).tag(s) }
                    }
                } footer: {
                    Text("Visits the stitched stops in the order they were taken. At each stop the view turns slowly from the way you arrived toward the next stop, then fades into it.")
                }
                Section {
                    Button { make() } label: { Label("Make video", systemImage: "film") }
                        .disabled(stopCount == 0 || job.running)
                } footer: {
                    Text(stopCount == 0 ? "Stitch the tour's stops first."
                                        : "1080p, 30 frames a second, H.264 (.mp4). Keep the app open while it is made.")
                }
            }
            .navigationTitle("Tour video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(job.running) } }
            .overlay { VideoProgressCard(job: job) }
            .interactiveDismissDisabled(job.running)
            .sheet(isPresented: $job.sharing) {
                if let url = job.doneURL { ShareSheet(items: [url]) }
            }
            .task {
                let f = folder
                let count = await Task.detached(priority: .userInitiated) { TourVideoMaker.stops(folder: f).count }.value
                if count != stopCount { stopCount = count }
            }
        }
    }

    private func make() {
        let folder = self.folder, name = project.name, shape = self.shape
        job.start { cancel, progress in
            try TourVideoMaker.make(folder: folder, name: name, shape: shape, cancel: cancel, progress: progress)
        }
    }
}

// MARK: - Hook-up on the scan page

/// Adds the fly-through sheet, the saved views and their "saved" notice to a scan page.
struct FlyThroughHookup: ViewModifier {
    let project: ScanProject
    let folder: URL
    @ObservedObject var views: FlyViewList
    @Binding var showVideo: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showVideo) { FlyThroughSheet(project: project, folder: folder, list: views) }
            .overlay(alignment: .top) {
                if let text = views.notice {
                    Text(text)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 52)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .task { views.load(folder: folder) }
    }
}
