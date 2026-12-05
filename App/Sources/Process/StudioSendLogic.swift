import Foundation

// Plan G2: the parts of automatic sending to Scanvas Studio that need only Foundation, so they can be tested on
// their own (Tests/StudioTransfer/main.swift): the per-scan record, the retry decision, which files to send, and the
// status texts.

/// A scan that is to be (or is being) sent to Studio, saved as studio-send.json in the scan's folder. It is not in
/// Raw/, so it is never sent itself. Removed when a send completes. Old scans have no record.
struct StudioSendRecord: Codable, Equatable {
    static let fileName = "studio-send.json"

    /// Waiting to be sent automatically (set only while "Send raw scans automatically" is on). A record with
    /// `pending` false belongs to a "Send now" that did not complete; it is not retried without the user.
    var pending: Bool
    /// The transfer id used for every attempt, so a retry overwrites Studio's half-received copy in its Inbox
    /// instead of leaving another one there.
    var transfer: String
    var attempts: Int = 0
    /// A pairing code Studio refused: not tried again automatically until the saved code changes.
    var refusedCode: String?
    var lastError: String?
    var updated: Date = Date()

    init(pending: Bool, transfer: String = UUID().uuidString) {
        self.pending = pending
        self.transfer = transfer
    }

    static func url(in folder: URL) -> URL { folder.appendingPathComponent(fileName) }

    /// Any thread.
    static func load(in folder: URL) -> StudioSendRecord? {
        guard let data = try? Data(contentsOf: url(in: folder)) else { return nil }
        return try? JSONDecoder().decode(StudioSendRecord.self, from: data)
    }

    /// Writes into the scan's existing folder only (a scan deleted meanwhile stays deleted). Any thread.
    func save(in folder: URL) {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: Self.url(in: folder), options: .atomic)
    }

    static func remove(in folder: URL) {
        try? FileManager.default.removeItem(at: url(in: folder))
    }
}

/// When to look for Studio and when to send without asking.
enum StudioSendRules {
    /// What happened that might start discovery. Starting discovery shows iOS's local network prompt the first
    /// time, so it starts only for people who use raw capture or Studio.
    enum Trigger {
        case rawScanFinished
        case transferScreenOpened
        case appActivated
        case pendingPageOpened
    }

    static func shouldDiscover(_ trigger: Trigger, autoSend: Bool, pendingCount: Int) -> Bool {
        switch trigger {
        case .rawScanFinished, .transferScreenOpened:
            return true
        case .appActivated, .pendingPageOpened:
            return autoSend && pendingCount > 0
        }
    }

    /// Whether a scan may be sent now without the user asking.
    static func mayAutoSend(_ record: StudioSendRecord?, autoSend: Bool, inForeground: Bool,
                            studioFound: Bool, code: String, busy: Bool) -> Bool {
        guard autoSend, inForeground, studioFound, !busy else { return false }
        guard let record, record.pending else { return false }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let refused = record.refusedCode, refused == trimmed { return false }
        return true
    }

    /// Which of the Studios found to send to: the one last used if it is there, otherwise the first by name (so the
    /// choice doesn't change with the order Bonjour reports them in). Nil when none was found.
    static func choose(names: [String], lastName: String?) -> Int? {
        guard !names.isEmpty else { return nil }
        if let lastName, let i = names.firstIndex(of: lastName) { return i }
        var best = 0
        for i in 1..<names.count where names[i] < names[best] { best = i }
        return best
    }

    /// The files to upload, given the files Studio says it already has (relative path → size). A file is skipped
    /// only when Studio has it at exactly the same size. Today's Studio has no way to say what it has, so the app
    /// passes an empty list and every file is sent.
    static func filesToSend(_ files: [(path: String, size: Int64)], receiverHas: [String: Int64]) -> [(path: String, size: Int64)] {
        guard !receiverHas.isEmpty else { return files }
        return files.filter { file in
            guard let have = receiverHas[file.path] else { return true }
            return have != file.size
        }
    }

    /// 0…100, rounded down, so 100 % shows only when everything is sent.
    static func percent(_ fraction: Double) -> Int {
        guard fraction.isFinite else { return 0 }
        let p = Int((fraction * 100).rounded(.down))
        return min(100, max(0, p))
    }
}

/// What the scan's page (and the finish screen) says about sending to Studio. Nil means nothing is shown.
enum StudioSendStatus: Equatable {
    /// Looking for Studio for a scan that is to be sent automatically.
    case looking
    /// "Send now" (automatic sending off): Studio is visible.
    case offer(computer: String)
    /// Will be sent when the scan has finished processing on the phone.
    case waiting(computer: String)
    case sending(computer: String, fraction: Double, again: Bool)
    case sent(computer: String)
    case notFound(lastName: String?)
    case noCode(computer: String)
    case refused(computer: String)
    /// The app left the screen during a send. `autoRetry`: it is sent again by itself.
    case stopped(autoRetry: Bool)
    case failed(String)

    /// Plan E4: looked up in Localizable (NSLocalizedString keeps this file plain Foundation for its test, which
    /// has no strings table and so gets these English texts).
    var text: String {
        switch self {
        case .looking:
            return NSLocalizedString("Looking for Scanvas Studio…", comment: "")
        case .offer(let computer):
            return String(format: NSLocalizedString("Scanvas Studio is open on %@.", comment: ""), computer)
        case .waiting(let computer):
            return String(format: NSLocalizedString("Sends to %@ when processing has finished…", comment: ""), computer)
        case .sending(_, let fraction, let again):
            let percent: Int = StudioSendRules.percent(fraction)
            if again { return String(format: NSLocalizedString("Sending to Studio again… %lld%%", comment: ""), percent) }
            return String(format: NSLocalizedString("Sending to Studio… %lld%%", comment: ""), percent)
        case .sent(let computer):
            return String(format: NSLocalizedString("Sent to %@. Scanvas Studio is processing it.", comment: ""), computer)
        case .notFound(let lastName):
            guard let lastName, !lastName.isEmpty else {
                return NSLocalizedString("Studio not found: send it later from the scan's page.", comment: "")
            }
            return String(format: NSLocalizedString("Studio (%@) not found: send it later from the scan's page.", comment: ""), lastName)
        case .noCode(let computer):
            return String(format: NSLocalizedString("Scanvas Studio is open on %@, but no pairing code is saved. Send it once from ⋯ › Send to computer.", comment: ""), computer)
        case .refused(let computer):
            return String(format: NSLocalizedString("%@ refused the pairing code. Send it from ⋯ › Send to computer with the code shown in Studio.", comment: ""), computer)
        case .stopped(let autoRetry):
            if autoRetry {
                return NSLocalizedString("Sending stopped when Scanvas left the screen. It is sent again when Scanvas is open and finds Studio.", comment: "")
            }
            return NSLocalizedString("Sending stopped when Scanvas left the screen.", comment: "")
        case .failed(let message):
            return String(format: NSLocalizedString("Couldn't send to Studio: %@", comment: ""), message)
        }
    }

    /// Still going (no button to start another send).
    var busy: Bool {
        switch self {
        case .looking, .waiting, .sending: return true
        default: return false
        }
    }
}
