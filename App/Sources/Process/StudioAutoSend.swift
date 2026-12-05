import Foundation
import Combine
import UIKit

// Plan G2: sending finished raw scans to Scanvas Studio without opening "Send to computer".
//
// - When a Space or Pipes scan with raw capture finishes, Studio is looked for on the local network for a couple of
//   seconds. With automatic sending off, a Studio found then is offered ("Send to <computer> now"); nothing is shown
//   otherwise. With it on, the scan is marked pending (studio-send.json) and sent without asking as soon as Studio is
//   found and the phone has finished processing the scan.
// - Pending scans are tried again when the app comes to the front and when a pending scan's page is opened, only
//   while automatic sending is on. Discovery never starts at launch for anyone else (it shows iOS's local network
//   prompt the first time).
// - Sending needs the app in front (no background URLSession). When the app leaves the screen the send is cancelled,
//   the scan stays pending and its page says so.
// - Studio's receiver cannot say which files it already has, so every attempt sends every file again (under the
//   same transfer id, so Studio's half-received copy is overwritten rather than duplicated).
//
// Everything here runs on the main thread; the upload itself runs in StudioTransfer.send.

@MainActor
final class StudioAutoSend: ObservableObject {
    static let shared = StudioAutoSend()

    /// Settings › "Send raw scans automatically on Wi-Fi". Off by default: it sends data off the phone.
    static let autoKey = "studioAutoSend"
    /// The name of the last Studio a scan was sent to. For display only: Studio is always looked for afresh.
    static let lastNameKey = "studioLastName"
    static let codeKey = "studioCode"
    /// How long to look for Studio before deciding it isn't there.
    static let discoverySeconds: Double = 2.5

    static var autoEnabled: Bool { UserDefaults.standard.bool(forKey: autoKey) }
    private static var code: String { UserDefaults.standard.string(forKey: codeKey) ?? "" }
    private static var lastName: String? { UserDefaults.standard.string(forKey: lastNameKey) }

    @Published private(set) var statuses: [UUID: StudioSendStatus] = [:]

    private let browser = StudioBrowser()
    private var browsing = false
    private var found: [StudioComputer] = []
    private var foundWatch: AnyCancellable?
    /// The Studio offered for a scan ("Send now"), used if it is no longer listed when the button is tapped.
    private var offered: [UUID: StudioComputer] = [:]
    /// Scans waiting to be sent, in order. A scan is sent when its processing on the phone has finished.
    private var queue: [UUID] = []
    private var queuedAt: [UUID: Date] = [:]
    /// A scan that still isn't saved this long after it was queued is given up on (e.g. saving failed).
    static let readyTimeout: TimeInterval = 30 * 60
    /// Pending scans already tried since the app last came to the front (so a failure is not retried in a loop).
    private var tried: Set<UUID> = []
    /// The scan being sent now. Published so "Send to computer" can hold back its own send buttons.
    @Published private(set) var currentID: UUID?
    /// Scans the user asked to send ("Send now", "Try again"), as opposed to pending automatic ones.
    private var requested: Set<UUID> = []
    private var activatedOnce = false
    private var currentTask: Task<Void, Never>?
    private var readyPoll: Task<Void, Never>?
    private var stopBrowsing: Task<Void, Never>?
    private var inForeground = true
    /// The scan whose "Send to computer" screen is open: that screen sends it, so this waits.
    private var screenOpen: UUID?
    private var idleBefore = false

    private init() {
        foundWatch = browser.$found.sink { [weak self] list in
            Task { @MainActor in self?.foundChanged(list) }
        }
    }

    func isSending(_ id: UUID) -> Bool { currentID == id }

    // MARK: Events

    /// A Space or Pipes scan with raw capture has just finished (its processing may still be running). Never waits.
    func scanFinished(_ project: ScanProject) {
        let id = project.id
        guard StudioSendRules.shouldDiscover(.rawScanFinished, autoSend: Self.autoEnabled, pendingCount: 0) else { return }
        let auto = Self.autoEnabled
        if auto {
            StudioSendRecord(pending: true).save(in: ProjectStore.folder(for: id))
            setStatus(id, .looking)
        }
        startDiscovery()
        afterDiscoveryWindow { [weak self] in self?.discoveryWindowEnded(for: id, auto: auto) }
    }

    /// "Send to <computer> now" (or "Try again") tapped. The pairing code must already be saved.
    func sendNow(_ id: UUID) {
        guard currentID != id, !queue.contains(id) else { return }
        var record = StudioSendRecord.load(in: ProjectStore.folder(for: id)) ?? StudioSendRecord(pending: Self.autoEnabled)
        if Self.autoEnabled { record.pending = true }
        record.save(in: ProjectStore.folder(for: id))
        tried.remove(id)
        requested.insert(id)
        startDiscovery()
        if found.isEmpty && offered[id] == nil {
            // Asked for by the user (a retry): look for a moment first.
            setStatus(id, .looking)
            afterDiscoveryWindow { [weak self] in
                guard let self else { return }
                if self.found.isEmpty {
                    self.setStatus(id, .notFound(lastName: Self.lastName))
                    self.releaseDiscoverySoon()
                } else {
                    self.enqueue(id)
                }
            }
            return
        }
        enqueue(id)
    }

    /// "Not now" on the offer.
    func dismissOffer(_ id: UUID) {
        offered[id] = nil
        if case .offer = statuses[id] { setStatus(id, nil) }
        releaseDiscoverySoon()
    }

    /// A scan's page was opened: with automatic sending on, a pending scan is tried again.
    func pageOpened(_ id: UUID) {
        guard inForeground, currentID != id, !queue.contains(id) else { return }
        let record = StudioSendRecord.load(in: ProjectStore.folder(for: id))
        let pending = record?.pending == true ? 1 : 0
        guard StudioSendRules.shouldDiscover(.pendingPageOpened, autoSend: Self.autoEnabled, pendingCount: pending) else { return }
        tried.remove(id)
        retryPending([id])
    }

    /// The app came to the front: at launch and back from the background (not after a mere interruption such as
    /// Control Center, when nothing was stopped).
    func appBecameActive() {
        let fromBackground = !inForeground || !activatedOnce
        activatedOnce = true
        inForeground = true
        guard fromBackground else { return }
        tried.removeAll()
        pump()
        guard Self.autoEnabled else { return }
        let pending = Self.pendingProjects()
        guard StudioSendRules.shouldDiscover(.appActivated, autoSend: true, pendingCount: pending.count) else { return }
        retryPending(pending)
    }

    /// The app left the screen: stop sending (the scan stays pending) and stop looking.
    func appWentToBackground() {
        inForeground = false
        if let id = currentID {
            let record = StudioSendRecord.load(in: ProjectStore.folder(for: id))
            setStatus(id, .stopped(autoRetry: record?.pending == true))
            currentTask?.cancel()
        }
        for id in queue where id != currentID {
            if statuses[id]?.busy == true { setStatus(id, nil) }
        }
        queue.removeAll()
        queuedAt.removeAll()
        readyPoll?.cancel()
        readyPoll = nil
        stopDiscovery()
    }

    func transferScreenOpened(_ id: UUID) { screenOpen = id }

    func transferScreenClosed(_ id: UUID) {
        guard screenOpen == id else { return }
        screenOpen = nil
        // Sent from that screen: the record is gone, so what was shown here no longer applies.
        if StudioSendRecord.load(in: ProjectStore.folder(for: id)) == nil, currentID != id {
            if statuses[id] != nil, !isSent(id) { setStatus(id, nil) }
            queue.removeAll { $0 == id }
        }
        pump()
    }

    // MARK: Discovery

    private func startDiscovery() {
        stopBrowsing?.cancel()
        stopBrowsing = nil
        guard !browsing else { return }
        browsing = true
        browser.start()
    }

    private func stopDiscovery() {
        stopBrowsing?.cancel()
        stopBrowsing = nil
        guard browsing else { return }
        browsing = false
        browser.stop()
        found = []
    }

    /// Stops looking a minute after the last thing that needed it, unless something needs it again.
    private func releaseDiscoverySoon() {
        guard browsing, currentID == nil, queue.isEmpty else { return }
        stopBrowsing?.cancel()
        stopBrowsing = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled, let self else { return }
            if self.currentID == nil && self.queue.isEmpty { self.stopDiscovery() }
        }
    }

    private func afterDiscoveryWindow(_ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.discoverySeconds * 1_000_000_000))
            action()
        }
    }

    private func discoveryWindowEnded(for id: UUID, auto: Bool) {
        guard inForeground else { return }
        if auto {
            if found.isEmpty {
                setStatus(id, .notFound(lastName: Self.lastName))
                releaseDiscoverySoon()
            } else {
                enqueue(id)
            }
            return
        }
        guard let computer = pick() else {
            releaseDiscoverySoon()
            return
        }
        offered[id] = computer
        setStatus(id, .offer(computer: computer.name))
        // The offer keeps the computer it found; looking stops after a while if it isn't taken up.
        releaseDiscoverySoon()
    }

    private func foundChanged(_ list: [StudioComputer]) {
        guard browsing else { return }
        found = list
        guard !list.isEmpty, Self.autoEnabled, inForeground else { return }
        // A Studio appeared: pending scans waiting for one go now.
        for (id, status) in statuses {
            if case .notFound = status, !tried.contains(id), StudioSendRecord.load(in: ProjectStore.folder(for: id))?.pending == true {
                enqueue(id)
            }
        }
    }

    private func pick() -> StudioComputer? {
        let names = found.map { $0.name }
        guard let i = StudioSendRules.choose(names: names, lastName: Self.lastName) else { return nil }
        return found[i]
    }

    private func retryPending(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids where statuses[id] == nil || statuses[id]?.busy == false {
            // A send cut off by leaving the app keeps saying so until the new attempt starts.
            if case .stopped = statuses[id] { continue }
            setStatus(id, .looking)
        }
        startDiscovery()
        afterDiscoveryWindow { [weak self] in
            guard let self, self.inForeground else { return }
            for id in ids {
                if self.found.isEmpty {
                    if self.currentID != id { self.setStatus(id, .notFound(lastName: Self.lastName)) }
                } else {
                    self.enqueue(id)
                }
            }
            if self.found.isEmpty { self.releaseDiscoverySoon() }
        }
    }

    // MARK: Sending

    private func enqueue(_ id: UUID) {
        guard currentID != id, !queue.contains(id) else { return }
        queue.append(id)
        queuedAt[id] = Date()
        pump()
    }

    /// Starts the next scan that is ready. Waits (polling once a second) for scans still being processed.
    private func pump() {
        guard currentTask == nil, inForeground else { return }
        var index = 0
        while index < queue.count {
            let id = queue[index]
            let folder = ProjectStore.folder(for: id)
            if !FileManager.default.fileExists(atPath: folder.path) {
                // Deleted (or cancelled before it was saved).
                queue.remove(at: index)
                setStatus(id, nil)
                continue
            }
            if !isReady(id) {
                let since = queuedAt[id] ?? Date()
                if Date().timeIntervalSince(since) > Self.readyTimeout {
                    queue.remove(at: index)
                    queuedAt[id] = nil
                    setStatus(id, .failed(String(localized: "the scan wasn't saved on the phone, so there is nothing to send yet.")))
                    continue
                }
                index += 1
                continue
            }
            queue.remove(at: index)
            queuedAt[id] = nil
            if start(id) { return }
        }
        if queue.isEmpty {
            readyPoll?.cancel()
            readyPoll = nil
            releaseDiscoverySoon()
            return
        }
        for id in queue where mayShowWaiting(statuses[id]) {
            if let c = offered[id] ?? pick() { setStatus(id, .waiting(computer: c.name)) }
        }
        guard readyPoll == nil else { return }
        readyPoll = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.readyPoll = nil
            self.pump()
        }
    }

    private func mayShowWaiting(_ status: StudioSendStatus?) -> Bool {
        guard let status else { return true }
        switch status {
        case .looking, .offer, .stopped, .notFound, .failed: return true
        default: return false
        }
    }

    /// The raw capture is complete and the phone has finished with the scan (project.json written, no processing).
    private func isReady(_ id: UUID) -> Bool {
        guard screenOpen != id else { return false }
        guard !ProcessingCenter.shared.isRunning(id) else { return false }
        let folder = ProjectStore.folder(for: id)
        let raw = folder.appendingPathComponent(RawRecorder.folderName).appendingPathComponent("capture.json")
        guard FileManager.default.fileExists(atPath: raw.path) else { return false }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(ProjectFile.info).path)
    }

    /// Starts sending one scan. False when it can't be sent now (its status says why).
    private func start(_ id: UUID) -> Bool {
        let folder = ProjectStore.folder(for: id)
        guard let project = ProjectStore.readInfo(id) else { return false }
        var record = StudioSendRecord.load(in: folder) ?? StudioSendRecord(pending: false)
        let asked = requested.contains(id)
        guard let computer = pick() ?? offered[id] else {
            setStatus(id, .notFound(lastName: Self.lastName))
            return false
        }
        let code = Self.code.trimmingCharacters(in: .whitespacesAndNewlines)
        if code.isEmpty {
            setStatus(id, .noCode(computer: computer.name))
            return false
        }
        if !asked, let refused = record.refusedCode, refused == code {
            setStatus(id, .refused(computer: computer.name))
            return false
        }
        let auto = StudioSendRules.mayAutoSend(record, autoSend: Self.autoEnabled, inForeground: inForeground,
                                               studioFound: true, code: code, busy: currentID != nil)
        guard asked || auto else {
            // Automatic sending was turned off meanwhile.
            setStatus(id, nil)
            return false
        }
        let again = record.attempts > 0
        record.attempts += 1
        record.updated = Date()
        record.save(in: folder)
        tried.insert(id)
        offered[id] = nil
        currentID = id
        setStatus(id, .sending(computer: computer.name, fraction: 0, again: again))
        idleBefore = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        let package = RawPackage(project: project)
        let transfer = record.transfer
        let pendingNow = record.pending
        currentTask = Task { [weak self] in
            var outcome: StudioSendStatus
            var refused = false
            do {
                _ = try await StudioTransfer.send(package, to: computer, code: code, transfer: transfer) { p in
                    self?.progressed(id, computer: computer.name, fraction: p.fraction, again: again)
                }
                outcome = .sent(computer: computer.name)
            } catch let e as StudioTransfer.SendError {
                refused = e.refused
                outcome = e.refused ? .refused(computer: computer.name) : .failed(e.message)
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    outcome = .stopped(autoRetry: pendingNow)
                } else {
                    outcome = .failed(String(localized: "couldn't reach \(computer.name) (\(error.localizedDescription)). Keep Scanvas Studio open on the same Wi-Fi."))
                }
            }
            self?.ended(id, outcome, refusedCode: refused ? code : nil)
        }
        return true
    }

    private func progressed(_ id: UUID, computer: String, fraction: Double, again: Bool) {
        guard currentID == id, inForeground else { return }
        let next = StudioSendStatus.sending(computer: computer, fraction: fraction, again: again)
        // Publish only when the shown percentage changes.
        if case .sending(_, let old, _) = statuses[id],
           StudioSendRules.percent(old) == StudioSendRules.percent(fraction) { return }
        setStatus(id, next)
    }

    private func ended(_ id: UUID, _ outcome: StudioSendStatus, refusedCode: String?) {
        let folder = ProjectStore.folder(for: id)
        UIApplication.shared.isIdleTimerDisabled = idleBefore
        currentID = nil
        currentTask = nil
        requested.remove(id)
        switch outcome {
        case .sent(let computer):
            StudioSendRecord.remove(in: folder)
            UserDefaults.standard.set(computer, forKey: Self.lastNameKey)
        default:
            if var record = StudioSendRecord.load(in: folder) {
                if let refusedCode { record.refusedCode = refusedCode }
                record.lastError = outcome.text
                record.updated = Date()
                record.save(in: folder)
            }
        }
        // Leaving the app already said "stopped"; a late error from the cancelled upload doesn't replace it.
        if inForeground || isSent(outcome) { setStatus(id, outcome) }
        pump()
    }

    private func isSent(_ id: UUID) -> Bool {
        guard let s = statuses[id] else { return false }
        return isSent(s)
    }

    private func isSent(_ status: StudioSendStatus) -> Bool {
        if case .sent = status { return true }
        return false
    }

    private func setStatus(_ id: UUID, _ status: StudioSendStatus?) {
        guard statuses[id] != status else { return }
        statuses[id] = status
    }

    /// Scans with a pending record. Cheap (one small file per scan folder at most). Any thread.
    nonisolated static func pendingProjects() -> [UUID] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: ProjectStore.scansRoot, includingPropertiesForKeys: nil)) ?? []
        var out: [UUID] = []
        for dir in dirs {
            guard let id = UUID(uuidString: dir.lastPathComponent) else { continue }
            guard fm.fileExists(atPath: StudioSendRecord.url(in: dir).path) else { continue }
            guard StudioSendRecord.load(in: dir)?.pending == true else { continue }
            out.append(id)
        }
        return out
    }
}
