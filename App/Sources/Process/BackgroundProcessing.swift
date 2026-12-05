import Foundation
import UIKit
import BackgroundTasks
import UserNotifications

// Plan E2: Space processing that survives leaving the app.
//
// What the code guarantees, and what is left to iOS:
// - Every run holds a UIApplication background task, so it keeps running for the short time iOS allows after the
//   app leaves the screen (usually about 30 s, not guaranteed). When that time runs out, the run is asked to stop at
//   its next step boundary and the background task is ended; iOS then suspends the app, freezing the run where it
//   is. If the app comes back to the front, the run simply carries on (the stop request is withdrawn).
// - Each finished step is saved (see ProcessingState.swift). If iOS ends the suspended app (memory, app switcher,
//   restart), the scan's page offers "Continue processing" from the last finished step, and continues by itself if
//   the app comes back to the front on that page.
// - When the app goes to the background with unfinished processing, a BGProcessingTask is requested. iOS decides
//   if and when it runs (often only on power, overnight); when it does, unfinished scans are continued in turn.
// - A local notification says "<scan> is ready" when a run finishes while the app is not in front.

/// A UIApplication background task for one run. Main thread.
@MainActor
final class BackgroundGrace {
    private var id: UIBackgroundTaskIdentifier = .invalid
    var active: Bool { id != .invalid }

    /// `onExpire` runs on the main thread just before iOS's time is up; the task is ended right after it.
    func begin(_ name: String, onExpire: @escaping () -> Void) {
        guard id == .invalid else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                onExpire()
                self?.end()
            }
        }
    }

    func end() {
        guard id != .invalid else { return }
        let ending = id
        id = .invalid
        UIApplication.shared.endBackgroundTask(ending)
    }
}

/// Hands a large value to a background run once, so the closure that started it does not keep it alive.
final class Handoff<Value> {
    private var value: Value?
    init(_ value: Value) { self.value = value }
    func take() -> Value? {
        let v = value
        value = nil
        return v
    }
}

/// Runs Space processing jobs and tells the screens how they are going. Main thread.
@MainActor
final class ProcessingCenter: ObservableObject {
    static let shared = ProcessingCenter()

    struct Activity: Equatable {
        var status: String
        var progress: Double
    }

    enum Outcome: Equatable {
        case done
        /// Stopped at a step boundary when asked to (background time ran out, or the scan was deleted).
        case stopped
        case failed(String)
    }

    /// Jobs running now.
    @Published private(set) var activity: [UUID: Activity] = [:]
    /// How the last job of each scan ended, this session.
    @Published private(set) var outcomes: [UUID: Outcome] = [:]

    private var controls: [UUID: ProcessingControl] = [:]
    private var graces: [UUID: BackgroundGrace] = [:]
    private var waiters: [UUID: [CheckedContinuation<Outcome, Never>]] = [:]
    /// Set when a background processing task's time ran out: no further scans are started in it.
    private var stopAllRequested = false

    func isRunning(_ id: UUID) -> Bool { controls[id] != nil }

    // MARK: Starting

    /// A Space scan has just finished (called by MeshScanView after `scanner.stop()`). Saves raw capture if on,
    /// takes the inputs from the scanner, saves them with processing.json (when resumable processing is on and there
    /// is room), writes project.json so the scan is listed, and processes. Without saved inputs it processes in
    /// memory as before E2 and project.json is written only at the end.
    func finishSpaceScan(_ project: ScanProject, collected: MeshData, scanner: MeshScanner,
                         smooth: Bool, colour: Bool, fillHoles: Bool) {
        let id = project.id
        guard controls[id] == nil else { return }
        let control = begin(id)
        let resumable = SpaceProcessing.resumableEnabled
        let box = Handoff(collected)
        Task.detached(priority: .userInitiated) {
            let folder = ProjectStore.folder(for: id)
            let report = ProcessingCenter.reporter(id)
            var mesh: MeshData? = box.take()
            if let raw = scanner.raw, let m = mesh {
                report(String(localized: "Saving raw capture…"), 0.005)
                raw.finish(anchors: scanner.anchorTransforms(), poseAnchors: scanner.poseAnchorTransforms(), mesh: m, kind: "space")
            }
            var inputs: SpaceProcessing.Inputs? = SpaceProcessing.inputs(mesh ?? MeshData(), scanner: scanner)
            mesh = nil
            let photoFrames = inputs?.frames.filter { $0.photo >= 0 }.count ?? 0
            let settings = SpaceProcessing.settings(smooth: smooth, colour: colour, fillHoles: fillHoles, photoFrames: photoFrames)
            let notes = inputs?.notes ?? ProcessingNotes(coverage: "", overlay: nil, startHold: "", warnings: nil)
            var state = ProcessingState(stage: .inputsSaved, settings: settings, notes: notes)
            var persist = false
            var note: String?
            if resumable, let given = inputs {
                report(String(localized: "Saving scan data…"), 0.008)
                do {
                    state = try SpaceProcessing.saveInputs(given, settings: settings, folder: folder)
                    persist = true
                    // From here on the scan is listed and can be continued if processing is cut off.
                    try? ProjectStore.writeInfo(project)
                } catch {
                    note = "resumable processing off for this scan: inputs not saved (\(error.localizedDescription))"
                }
            }
            if let note { state.notes.coverage += "; " + note }
            let run = SpaceRun(folder: folder, state: state, persist: persist, control: control, report: report)
            if let given = inputs { run.give(given) }
            inputs = nil
            let outcome = ProcessingCenter.execute(run, from: .mesh, id: id, fallback: project)
            await ProcessingCenter.shared.ended(id, outcome)
        }
    }

    /// Continues a scan's unfinished processing from its last finished step. False when there is nothing that can
    /// be continued. Does nothing (true) when it is already running.
    @discardableResult
    func resume(_ id: UUID) -> Bool {
        guard controls[id] == nil else { return true }
        let folder = ProjectStore.folder(for: id)
        guard case .run(let step) = ProcessingStateFile.plan(in: folder),
              let state = ProcessingStateFile.load(in: folder) else { return false }
        let control = begin(id)
        let fallback = ProjectStore.readInfo(id)
        Task.detached(priority: .userInitiated) {
            let run = SpaceRun(folder: folder, state: state, persist: true, control: control, report: ProcessingCenter.reporter(id))
            let outcome = ProcessingCenter.execute(run, from: step, id: id, fallback: fallback)
            await ProcessingCenter.shared.ended(id, outcome)
        }
        return true
    }

    /// Whether a scan's processing may be continued without the user asking (foreground return, background task).
    nonisolated static func autoResumable(_ id: UUID) -> Bool {
        let folder = ProjectStore.folder(for: id)
        guard ProcessingStateFile.plan(in: folder).canRun, let state = ProcessingStateFile.load(in: folder) else { return false }
        return state.mayAutoResume
    }

    /// Scans with a processing.json (listed ones only). Any thread.
    nonisolated static func unfinishedProjects() -> [UUID] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: ProjectStore.scansRoot, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { dir -> UUID? in
            guard let id = UUID(uuidString: dir.lastPathComponent) else { return nil }
            guard ProcessingStateFile.exists(in: dir) else { return nil }
            guard fm.fileExists(atPath: dir.appendingPathComponent(ProjectFile.info).path) else { return nil }
            return id
        }
    }

    // MARK: Stopping and app state

    /// Stop at the next step boundary (e.g. the scan is being deleted).
    func requestStop(_ id: UUID) {
        controls[id]?.requestStop()
    }

    func requestStopAll() {
        stopAllRequested = true
        for control in controls.values { control.requestStop() }
    }

    /// The app is in front: running jobs carry on instead of stopping, with a fresh background grace.
    func appBecameActive() {
        stopAllRequested = false
        for (id, control) in controls {
            control.cancelStop()
            let grace = graces[id] ?? BackgroundGrace()
            graces[id] = grace
            grace.begin("Scanvas processing") { control.requestStop() }
        }
    }

    /// The app left the screen: ask iOS for background processing time if anything is unfinished.
    func appWentToBackground() {
        let unfinished = !controls.isEmpty || Self.unfinishedProjects().contains { Self.autoResumable($0) }
        if unfinished { BackgroundProcessing.schedule() }
    }

    /// For a background processing task: lets running jobs finish, then continues every unfinished scan in turn.
    /// True when nothing is left unfinished.
    func runUnfinished() async -> Bool {
        stopAllRequested = false
        var allDone = true
        for control in controls.values { control.cancelStop() }
        for id in Array(controls.keys) {
            if await wait(id) != .done { allDone = false }
        }
        for id in Self.unfinishedProjects() {
            if stopAllRequested { return false }
            guard Self.autoResumable(id), resume(id) else { continue }
            if await wait(id) != .done {
                allDone = false
                if stopAllRequested { return false }
            }
        }
        return allDone
    }

    /// Waits for a scan's job to end (returns at once with the last outcome if none is running).
    func wait(_ id: UUID) async -> Outcome? {
        guard controls[id] != nil else { return outcomes[id] }
        return await withCheckedContinuation { (c: CheckedContinuation<Outcome, Never>) in
            waiters[id, default: []].append(c)
        }
    }

    // MARK: Running

    private func begin(_ id: UUID) -> ProcessingControl {
        let control = ProcessingControl()
        controls[id] = control
        outcomes[id] = nil
        activity[id] = Activity(status: String(localized: "Starting…"), progress: 0)
        let grace = BackgroundGrace()
        graces[id] = grace
        grace.begin("Scanvas processing") { control.requestStop() }
        return control
    }

    /// Progress from the processing thread, shown on the main queue.
    nonisolated static func reporter(_ id: UUID) -> (String, Double) -> Void {
        return { text, value in
            Task { @MainActor in ProcessingCenter.shared.update(id, text, value) }
        }
    }

    private func update(_ id: UUID, _ text: String, _ value: Double) {
        guard controls[id] != nil else { return }
        let next = Activity(status: text, progress: value)
        if activity[id] != next { activity[id] = next }
    }

    /// Runs the steps and finishes the scan. Background thread.
    nonisolated static func execute(_ run: SpaceRun, from step: ProcessingStep, id: UUID, fallback: ScanProject?) -> Outcome {
        do {
            let (mesh, scene) = try run.run(from: step)
            _ = try SpaceProcessing.complete(projectID: id, fallback: fallback, mesh: mesh, scene: scene, folder: run.folder)
            return .done
        } catch is ProcessingStopped {
            return .stopped
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func ended(_ id: UUID, _ outcome: Outcome) {
        controls[id] = nil
        activity[id] = nil
        outcomes[id] = outcome
        graces[id]?.end()
        graces[id] = nil
        let list = waiters[id] ?? []
        waiters[id] = nil
        for w in list { w.resume(returning: outcome) }
        NotificationCenter.default.post(name: ProjectStore.changed, object: nil)
        let inFront = UIApplication.shared.applicationState == .active
        guard !inFront else { return }
        if outcome == .done {
            if let p = ProjectStore.readInfo(id) { Notifier.scanReady(p.name) }
        } else if Self.autoResumable(id) {
            BackgroundProcessing.schedule()
        }
    }
}

/// Local notifications (plan E2). Permission is asked the first time a Space scan is finished; if it is refused,
/// nothing is shown and everything else works the same.
enum Notifier {
    private static let askedKey = "askedNotificationPermission"

    static func askOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: askedKey) else { return }
        defaults.set(true, forKey: askedKey)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func scanReady(_ name: String) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(name) is ready")
        content.body = String(localized: "Processing has finished. Open Scanvas to see the scan.")
        content.sound = .default
        let request = UNNotificationRequest(identifier: "scan-ready-" + UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

/// The BGProcessingTask that continues unfinished Space processing when iOS allows it (plan E2).
enum BackgroundProcessing {
    /// `<bundle id>.processing`; Info.plist lists `$(PRODUCT_BUNDLE_IDENTIFIER).processing`, so it follows the
    /// bundle identifier the app was built with.
    static var identifier: String { (Bundle.main.bundleIdentifier ?? "scanvas") + ".processing" }

    /// Registering an identifier Info.plist does not permit would stop the app, so it is checked first.
    static var permitted: Bool {
        let list = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        return list.contains(identifier)
    }

    private static var registered = false

    /// Call from the app's init (before launch ends, as BGTaskScheduler requires). Main thread.
    static func register() {
        guard !registered, permitted else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(processing)
        }
    }

    /// Asks iOS to run the task some time later (replaces an earlier request). Any thread.
    static func schedule() {
        guard registered else { return }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = false
        request.requiresNetworkConnectivity = false
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("Background processing request failed: \(error)")
        }
    }

    private static func handle(_ task: BGProcessingTask) {
        let completion = TaskCompletion(task)
        task.expirationHandler = {
            // Time is up: stop at the next step boundary (each finished step is saved) and ask again for later.
            Task { @MainActor in ProcessingCenter.shared.requestStopAll() }
            completion.complete(false)
            schedule()
        }
        Task { @MainActor in
            let done = await ProcessingCenter.shared.runUnfinished()
            completion.complete(done)
            if !done && ProcessingCenter.unfinishedProjects().contains(where: { ProcessingCenter.autoResumable($0) }) {
                schedule()
            }
        }
    }

    /// Calls setTaskCompleted exactly once, from whichever side gets there first.
    private final class TaskCompletion {
        private let task: BGTask
        private let lock = NSLock()
        private var done = false

        init(_ task: BGTask) { self.task = task }

        func complete(_ success: Bool) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { task.setTaskCompleted(success: success) }
        }
    }
}
