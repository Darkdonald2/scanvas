import SwiftUI
import UniformTypeIdentifiers

// RawPackage, StudioLink, StudioComputer, StudioBrowser and StudioSender live in Process/StudioTransfer.swift.

/// "Send to computer": Wi-Fi straight into Scanvas Studio, or a zip through AirDrop, Files, OneDrive and so on.
struct RawTransferView: View {
    let project: ScanProject
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = StudioBrowser()
    @StateObject private var sender = StudioSender()
    /// Plan G2: an automatic send of this scan may be under way; this screen waits for it.
    @ObservedObject private var autoSend = StudioAutoSend.shared
    @AppStorage("studioCode") private var code = ""
    @AppStorage("studioAddress") private var manualAddress = ""
    @State private var zipURL: URL?
    @State private var zipping = false
    @State private var zipError: String?
    @State private var size: Int64 = 0
    @State private var frames = 0
    @State private var link: StudioLink?
    @State private var resultState = ""
    @State private var resultStep = ""
    @State private var resultProgress: Double = 0
    @State private var fetching = false
    @State private var imported: String?
    @State private var importError: String?
    @State private var pickingFile = false
    @State private var importing = false

    private var package: RawPackage { RawPackage(project: project) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Photos with depth", value: frames.formatted())
                    LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                } footer: {
                    Text("Scanvas Studio on a Mac or Windows PC turns this into a dense, sharp, photo-textured model.")
                }
                Section {
                    TextField("Pairing code shown in Scanvas Studio", text: $code)
                        .keyboardType(.numberPad)
                    if browser.found.isEmpty {
                        Label("Looking for Scanvas Studio on this Wi-Fi…", systemImage: "wifi").foregroundStyle(.secondary)
                    }
                    ForEach(browser.found) { computer in
                        Button { sender.send(package, to: computer, code: code) } label: {
                            Label("Send to \(computer.name)", systemImage: "desktopcomputer")
                        }
                        .disabled(sender.sending || code.isEmpty || autoSending)
                    }
                    HStack {
                        TextField("Or type its address, e.g. 192.168.1.20", text: $manualAddress)
                            .keyboardType(.numbersAndPunctuation).autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("Send") {
                            if let c = parse(manualAddress) { sender.send(package, to: c, code: code) }
                        }
                        .disabled(sender.sending || code.isEmpty || parse(manualAddress) == nil || autoSending)
                    }
                    if autoSending, let s = autoSend.statuses[project.id] {
                        Text(s.text).font(.footnote).foregroundStyle(.secondary)
                    }
                    if sender.sending || sender.done {
                        ProgressView(value: sender.progress)
                        Text(sender.status).font(.footnote)
                        if sender.sending { Button("Cancel", role: .destructive) { sender.cancel() } }
                    }
                    if let e = sender.error { Text(e).font(.footnote).foregroundStyle(.red) }
                } header: { Text("Send over Wi-Fi") } footer: {
                    Text("Open Scanvas Studio on the computer, keep this phone unlocked, and stay on the same Wi-Fi.")
                }
                if link != nil {
                    Section {
                        if let link {
                            LabeledContent("Sent to", value: link.computer)
                            if resultState == "done" {
                                Button { fetch() } label: {
                                    if fetching { HStack { ProgressView(); Text("Downloading…") } } else { Label("Get processed model", systemImage: "arrow.down.circle.fill") }
                                }
                                .disabled(fetching)
                            } else if resultState == "processing" || resultState == "waiting" {
                                ProgressView(value: resultProgress)
                                Text(resultStep.isEmpty ? String(localized: "Waiting to be processed…") : resultStep).font(.footnote)
                            } else if resultState == "failed" {
                                Text("Studio couldn't process it: \(resultStep)").font(.footnote).foregroundStyle(.red)
                            } else if !resultState.isEmpty {
                                Text(resultState).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    } header: { Text("Processed model") } footer: {
                        Text("When Studio finishes, bring the model back here. It replaces this scan's 3D view and exports.")
                    }
                }
                Section {
                    Button { pickingFile = true } label: {
                        if importing { HStack { ProgressView(); Text("Importing…") } } else { Label("Import processed model from Files…", systemImage: "square.and.arrow.down") }
                    }
                    .disabled(importing || fetching)
                    if let imported { Label(imported, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    if let importError { Label(importError, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.red) }
                } footer: {
                    Text("AirDrop or save model_textured.glb (or phone_model.glb if you chose Z up) from Studio's results folder to this phone, then pick it here.")
                }
                Section {
                    if let zipURL {
                        ShareLink(item: zipURL) { Label("Share zip…", systemImage: "square.and.arrow.up") }
                    } else {
                        Button { makeZip() } label: {
                            if zipping { HStack { ProgressView(); Text("Making zip…") } } else { Label("Make a zip", systemImage: "doc.zipper") }
                        }
                        .disabled(zipping)
                    }
                    if let zipError { Text(zipError).font(.footnote).foregroundStyle(.red) }
                } header: { Text("Or share a zip") } footer: {
                    Text("AirDrop it to a Mac, or save it to Files, iCloud Drive, OneDrive or a USB drive, then open it in Scanvas Studio.")
                }
                Section {
                    Link(destination: URL(string: "https://github.com/Darkdonald2/scanvas/releases/tag/studio")!) {
                        Label("Get Scanvas Studio", systemImage: "arrow.down.circle")
                    }
                }
            }
            .navigationTitle("Send to computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [UTType(filenameExtension: "glb") ?? .data, .data]) { result in
            switch result {
            case .success(let url): importFile(url)
            case .failure(let error): importError = String(localized: "Couldn't open that file: \(error.localizedDescription)")
            }
        }
        .task {
            // Follow Studio's progress while this screen is open.
            while !Task.isCancelled {
                if link == nil { link = StudioLink.load(package) }
                if let link, resultState != "done" { await poll(link) }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
        .onAppear {
            autoSend.transferScreenOpened(project.id)
            browser.start()
            UIApplication.shared.isIdleTimerDisabled = true
            let p = package
            Task.detached {
                let total = p.files().reduce(Int64(0)) { $0 + $1.size }
                let n = p.frameCount
                await MainActor.run { size = total; frames = n }
            }
        }
        .onDisappear {
            autoSend.transferScreenClosed(project.id)
            browser.stop()
            sender.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
            if let zipURL { try? FileManager.default.removeItem(at: zipURL) }
        }
    }

    private var autoSending: Bool { autoSend.currentID == project.id }

    private func parse(_ text: String) -> StudioComputer? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        let parts = t.split(separator: ":")
        let host = String(parts[0])
        let port = parts.count > 1 ? Int(parts[1]) ?? 8765 : 8765
        guard host.contains(".") || host.hasSuffix("local") else { return nil }
        return StudioComputer(name: host, host: host, port: port)
    }

    private func poll(_ link: StudioLink) async {
        var req = URLRequest(url: URL(string: "\(link.base)/result/\(link.transfer)")!)
        req.timeoutInterval = 4
        req.setValue(link.code, forHTTPHeaderField: "X-Scanvas-Code")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            resultState = String(localized: "Can't reach \(link.computer) right now. Keep Scanvas Studio open on the same Wi-Fi.")
            return
        }
        let state = json["state"] as? String ?? ""
        resultState = state == "unknown" ? String(localized: "Studio no longer knows this scan (it was restarted). Import the model from Files instead.") : state
        resultStep = json["step"] as? String ?? ""
        resultProgress = json["progress"] as? Double ?? 0
    }

    private func fetch() {
        guard let link else { return }
        fetching = true; importError = nil; imported = nil
        let folder = ProjectStore.folder(for: project.id)
        Task {
            do {
                var req = URLRequest(url: URL(string: "\(link.base)/result/\(link.transfer)/model.glb")!)
                req.timeoutInterval = 300
                req.setValue(link.code, forHTTPHeaderField: "X-Scanvas-Code")
                let (file, response) = try await URLSession.shared.download(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw StudioImport.ImportError(message: String(localized: "Studio couldn't send the model (error \(http.statusCode))."))
                }
                let tris = try await Task.detached { try StudioImport.apply(glb: file, to: folder) }.value
                try? FileManager.default.removeItem(at: file)
                imported = String(localized: "Imported \(tris.formatted()) triangles. Close this screen to see it.")
            } catch {
                importError = error.localizedDescription
            }
            fetching = false
        }
    }

    private func importFile(_ url: URL) {
        importError = nil; imported = nil; importing = true
        let folder = ProjectStore.folder(for: project.id)
        let access = url.startAccessingSecurityScopedResource()
        Task {
            do {
                let tris = try await Task.detached { try StudioImport.apply(glb: url, to: folder) }.value
                imported = String(localized: "Imported \(tris.formatted()) triangles. Close this screen to see it.")
            } catch {
                importError = error.localizedDescription
            }
            if access { url.stopAccessingSecurityScopedResource() }
            importing = false
        }
    }

    private func makeZip() {
        zipping = true; zipError = nil
        let p = package
        Task.detached {
            do {
                let url = try p.zip()
                await MainActor.run { zipURL = url; zipping = false }
            } catch {
                await MainActor.run { zipError = error.localizedDescription; zipping = false }
            }
        }
    }
}
