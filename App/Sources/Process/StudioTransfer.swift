import Foundation
import Combine
import Network

// Sending a raw capture to Scanvas Studio over the local network, without any screen (plan G2). Moved here from
// RawTransferView, which uses it unchanged; the automatic sender (StudioAutoSend) uses it too.
//
// Studio's receiver (studio/scanvas_studio/server.py, not changed by the app) speaks plain HTTP, every request
// carrying the pairing code in X-Scanvas-Code:
//   GET  /hello                        check the code
//   PUT  /upload/<transfer>/<path>     one whole file (no ranges; the file is overwritten)
//   POST /done/<transfer>?name=..&files=N
//   GET  /result/<transfer>            processing state; GET /result/<transfer>/model.glb the finished model
// There is no way to ask which files Studio already has, so a send always uploads every file. studio-send.json
// (StudioSendRecord) is in the scan's folder, outside Raw/, so it is never sent.

/// Where a scan was sent, so its processed model can be fetched back later.
struct StudioLink: Codable {
    var host: String
    var port: Int
    var transfer: String
    var code: String
    var computer: String

    static func url(_ package: RawPackage) -> URL { package.folder.appendingPathComponent("studio-link.json") }
    static func load(_ package: RawPackage) -> StudioLink? {
        (try? Data(contentsOf: url(package))).flatMap { try? JSONDecoder().decode(StudioLink.self, from: $0) }
    }
    func save(_ package: RawPackage) { try? JSONEncoder().encode(self).write(to: Self.url(package)) }
    var base: String { "http://\(host):\(port)" }
}

/// The raw capture saved with a scan, ready to go to Scanvas Studio.
struct RawPackage {
    let folder: URL
    let name: String

    init(project: ScanProject) {
        folder = ProjectStore.folder(for: project.id).appendingPathComponent(RawRecorder.folderName, isDirectory: true)
        name = project.name
    }

    static func exists(for project: ScanProject) -> Bool {
        FileManager.default.fileExists(atPath: ProjectStore.folder(for: project.id)
            .appendingPathComponent(RawRecorder.folderName).appendingPathComponent("capture.json").path)
    }

    /// Adds the scan's other data (pipe survey, name) so the computer has everything.
    func prepare() {
        let project = folder.deletingLastPathComponent()
        for file in [ProjectFile.pipes, ProjectFile.info] {
            let src = project.appendingPathComponent(file), dst = folder.appendingPathComponent(file)
            guard FileManager.default.fileExists(atPath: src.path) else { continue }
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.copyItem(at: src, to: dst)
        }
    }

    /// Every file, relative to the folder, with its size.
    func files() -> [(path: String, size: Int64)] {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return [] }
        var out: [(String, Int64)] = []
        let base = folder.standardizedFileURL.path + "/"
        for case let url as URL in e {
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard v?.isRegularFile == true, url.lastPathComponent != "studio-link.json" else { continue }
            out.append((String(url.standardizedFileURL.path.dropFirst(base.count)), Int64(v?.fileSize ?? 0)))
        }
        return out
    }

    var frameCount: Int {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("capture.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 0 }
        return json["frames"] as? Int ?? 0
    }

    /// Zips the folder (iOS does this itself when a folder is read "for uploading").
    func zip() throws -> URL {
        prepare()
        let safe = name.replacingOccurrences(of: "/", with: "-")
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe) raw.zip")
        try? FileManager.default.removeItem(at: out)
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.forUploading], error: &coordError) { zipURL in
            do { try FileManager.default.copyItem(at: zipURL, to: out) } catch { copyError = error }
        }
        if let e = coordError ?? copyError { throw e }
        return out
    }
}

/// A computer running Scanvas Studio, found on the Wi-Fi or typed in.
struct StudioComputer: Identifiable, Hashable {
    var name: String
    var host: String
    var port: Int
    var id: String { "\(host):\(port)" }
}

/// Finds Scanvas Studio on the local network (it advertises itself over Bonjour). The first `start()` is what makes
/// iOS ask for local network permission. Results arrive on the main queue.
final class StudioBrowser: ObservableObject {
    @Published var found: [StudioComputer] = []
    private var browser: NWBrowser?

    func start() {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_scanvas._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var list: [StudioComputer] = []
            for r in results {
                guard case let .bonjour(txt) = r.metadata, let addr = txt["addr"], let port = Int(txt["port"] ?? "") else { continue }
                var name = txt["name"] ?? "Computer"
                if case let .service(service, _, _, _) = r.endpoint { name = txt["name"] ?? service }
                if let host = addr.split(separator: ",").first.map(String.init), !host.isEmpty {
                    list.append(StudioComputer(name: name, host: host, port: port))
                }
            }
            DispatchQueue.main.async { self?.found = list }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() { browser?.cancel(); browser = nil }
}

/// Sends one raw capture to Scanvas Studio, one file at a time. No UI: progress goes to a callback.
enum StudioTransfer {
    struct SendError: Error {
        var message: String
        /// Studio refused the pairing code.
        var refused = false
    }

    /// Where a send has got to. `file` counts from 1.
    struct Progress {
        var file: Int
        var files: Int
        var fraction: Double
    }

    /// Checks the code with /hello, uploads every file of the package under `transfer`, then tells Studio it is
    /// complete, and saves the StudioLink. `report` runs on the main queue before each file and after each file.
    /// Throws CancellationError when the calling task is cancelled, SendError when Studio refuses, or the URL
    /// error when the computer can't be reached. Runs off the main queue (file listing, uploads).
    static func send(_ package: RawPackage, to computer: StudioComputer, code: String,
                     transfer: String = UUID().uuidString,
                     report: @escaping @MainActor (Progress) -> Void) async throws -> StudioLink {
        // Plan H1: plain HTTP is allowed only to IP addresses and .local names, so a typed name such as
        // studio-pc.lan is looked up first (off the main thread) and the IP address is used instead.
        let typed = computer.host
        let resolved = await Task.detached { LocalAddress.connectableHost(typed) }.value
        guard let host = resolved else {
            throw SendError(message: String(localized: "Couldn't find \(typed) on this network. Type the computer's IP address shown in Scanvas Studio instead."))
        }
        let base = "http://\(host):\(computer.port)"
        var hello = URLRequest(url: URL(string: base + "/hello")!)
        hello.timeoutInterval = 8
        hello.setValue(code, forHTTPHeaderField: "X-Scanvas-Code")
        let (_, response) = try await URLSession.shared.data(for: hello)
        try check(response)
        package.prepare()
        // Studio's receiver has no way to say which files it already has, so this is every file (plan G2).
        let files = StudioSendRules.filesToSend(package.files(), receiverHas: [:])
        let total = max(1, files.reduce(Int64(0)) { $0 + $1.size })
        var sent: Int64 = 0
        for (i, file) in files.enumerated() {
            try Task.checkCancellation()
            let before = Progress(file: i + 1, files: files.count, fraction: Double(sent) / Double(total))
            await MainActor.run { report(before) }
            let path = file.path.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
            var req = URLRequest(url: URL(string: "\(base)/upload/\(transfer)/\(path)")!)
            req.httpMethod = "PUT"
            req.timeoutInterval = 120
            req.setValue(code, forHTTPHeaderField: "X-Scanvas-Code")
            var attempt = 0
            while true {
                do {
                    let (_, r) = try await URLSession.shared.upload(for: req, fromFile: package.folder.appendingPathComponent(file.path))
                    try check(r)
                    break
                } catch {
                    attempt += 1
                    if attempt >= 3 || error is CancellationError { throw error }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            sent += file.size
            let after = Progress(file: i + 1, files: files.count, fraction: Double(sent) / Double(total))
            await MainActor.run { report(after) }
        }
        let name = package.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Scan"
        var finish = URLRequest(url: URL(string: "\(base)/done/\(transfer)?name=\(name)&files=\(files.count)")!)
        finish.httpMethod = "POST"
        finish.setValue(code, forHTTPHeaderField: "X-Scanvas-Code")
        let (_, r) = try await URLSession.shared.data(for: finish)
        try check(r)
        let link = StudioLink(host: host, port: computer.port, transfer: transfer, code: code, computer: computer.name)
        link.save(package)
        // Sent: no longer waiting to be sent automatically (plan G2).
        StudioSendRecord.remove(in: package.folder.deletingLastPathComponent())
        return link
    }

    private static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 403 { throw SendError(message: String(localized: "Wrong pairing code. Type the code shown in Scanvas Studio."), refused: true) }
        if http.statusCode >= 400 { throw SendError(message: String(localized: "The computer refused the file (error \(http.statusCode)).")) }
    }
}

/// The "Send to computer" screen's sender: StudioTransfer with published progress. Main thread.
@MainActor
final class StudioSender: ObservableObject {
    @Published var progress: Double = 0
    @Published var status = ""
    @Published var sending = false
    @Published var done = false
    @Published var error: String?
    private var task: Task<Void, Never>?

    typealias SendError = StudioTransfer.SendError

    func send(_ package: RawPackage, to computer: StudioComputer, code: String) {
        guard !sending else { return }
        sending = true; done = false; error = nil; progress = 0
        status = String(localized: "Connecting…")
        task = Task {
            do {
                _ = try await StudioTransfer.send(package, to: computer, code: code) { [weak self] p in
                    guard let self else { return }
                    self.status = String(localized: "Sending \(p.file) of \(p.files)…")
                    self.progress = p.fraction
                }
                status = String(localized: "Sent. Scanvas Studio is processing it now.")
                done = true
            } catch is CancellationError {
                status = String(localized: "Cancelled")
            } catch let e as SendError {
                error = e.message
            } catch {
                self.error = String(localized: "Couldn't reach the computer: \(error.localizedDescription). Check both are on the same Wi-Fi and Scanvas Studio is open.")
            }
            sending = false
        }
    }

    func cancel() { task?.cancel() }
}
