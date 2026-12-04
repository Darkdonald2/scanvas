import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("units") private var unitsRaw = UnitSystem.metric.rawValue
    @AppStorage("cadUnit") private var cadUnitRaw = CADUnit.millimetres.rawValue
    @AppStorage("wallThickness") private var wallThickness = 0.12
    @AppStorage("captureColour") private var captureColour = true
    @AppStorage("smoothMesh") private var smoothMesh = true
    @AppStorage("fillHoles") private var fillHoles = true
    @AppStorage("lockExposure") private var lockExposure = true
    @AppStorage("captureWarnings") private var captureWarnings = true
    @AppStorage("coverageView") private var coverageView = true
    @AppStorage("cleanMesh") private var cleanMesh = false
    @AppStorage("refineCameras") private var refineCameras = true
    @AppStorage("compactTextures") private var compactTextures = true
    @AppStorage("fullResPhotos") private var fullResPhotos = true
    @AppStorage("resumableProcessing") private var resumableProcessing = true
    @AppStorage("rawCapture") private var rawCapture = false
    @AppStorage("raw4K") private var raw4K = false
    @AppStorage(StudioAutoSend.autoKey) private var studioAutoSend = false
    @AppStorage(Tour.pathLinksKey) private var tourPathLinks = true
    @AppStorage(Tour.floorsKey) private var tourFloors = true
    @AppStorage(Tour.worldMapKey) private var tourWorldMap = true
    @AppStorage(PanoramaCaptureModel.brightWindowsKey) private var panoBrightWindows = true
    @AppStorage(PanoramaBuilder.floorPatchKey) private var panoFloorPatch = PanoramaStitcher.FloorPatch.blur.rawValue
    // Plan H3: guide and privacy policy (their section is just above About).
    @State private var showGuide = false
    @State private var showPrivacy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Units") {
                    Picker("Measurements", selection: $unitsRaw) {
                        ForEach(UnitSystem.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Picker("CAD export units", selection: $cadUnitRaw) {
                        ForEach(CADUnit.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                }
                Section {
                    Stepper(value: $wallThickness, in: 0.05...0.5, step: 0.01) {
                        LabeledContent("Wall thickness", value: (UnitSystem(rawValue: unitsRaw) ?? .metric).length(Float(wallThickness)))
                    }
                } header: { Text("Room scans") } footer: {
                    Text("RoomPlan measures wall surfaces, not their thickness. This value is used for walls in DXF, IFC and 3D exports.")
                }
                Section {
                    Toggle("Photo textures", isOn: $captureColour)
                    Toggle("Smooth mesh", isOn: $smoothMesh)
                    Toggle("Fill small holes", isOn: $fillHoles)
                    Toggle("Lock exposure while scanning", isOn: $lockExposure)
                    Toggle("Capture warnings", isOn: $captureWarnings)
                    Toggle("Coverage view", isOn: $coverageView)
                } header: { Text("Space scans") } footer: {
                    Text("Photo textures: takes photos while you scan and wraps the mesh in them afterwards. Smooth mesh: removes LiDAR bumps and noise. Fill small holes: closes small flat gaps in the mesh (up to 25 cm across); they take the colour around them. Lock exposure: keeps brightness and colour the same in every photo so walls don't look patchy; turn it off if you walk between very bright and very dark areas. Capture warnings: tells you to move more slowly, closer or further away, or that it's too dark (with a torch switch), and skips photos taken while moving too fast. Coverage view: tints the mesh green where it is well photographed and amber where weakly, and leaves what is not photographed yet clear (the eye button hides it during a scan); with it on, Finish first shows how much is well photographed when a lot is not. Turn photo textures off for very long scans to save memory.")
                }
                Section {
                    Toggle("Bright windows (two exposures)", isOn: $panoBrightWindows)
                    Picker("Floor", selection: $panoFloorPatch) {
                        Text("Off").tag(PanoramaStitcher.FloorPatch.off.rawValue)
                        Text("Blur").tag(PanoramaStitcher.FloorPatch.blur.rawValue)
                        Text("Disc with the scan's name").tag(PanoramaStitcher.FloorPatch.disc.rawValue)
                    }
                } header: { Text("360 photos and tours") } footer: {
                    Text("Bright windows: where a photo is more than a little blown out, a second, darker one is taken from the same direction (hold still a moment longer) and the two are combined, so windows keep their view. Floor: covers the floor straight down, where your feet and shadow show, by blending in the floor around it (Blur) or with a plain disc. Off keeps the photos' own floor. Both apply when a 360 or tour is stitched, so use Stitch again to compare.")
                }
                Section {
                    Toggle("Links follow the walked path", isOn: $tourPathLinks)
                    Toggle("One floor at a time", isOn: $tourFloors)
                    Toggle("Find the place again when adding stops", isOn: $tourWorldMap)
                } header: { Text("Tours") } footer: {
                    Text("The arrows in a tour lead only to stops you walked between, or to close stops along the way you walked, so they don't point through walls. Turn it off to link every stop within 5 m, as before. Tours taken before this version always link by distance. One floor at a time: stops more than 1.8 m apart in height are on different floors; the map shows one floor with a switch, and arrows up or down the stairs say Up or Down. Find the place again: each tour capture saves ARKit's map of the place (up to 60 MB), so Add stops can often work out where you are by itself; turn it off to always stand on an old stop and tap I'm here.")
                }
                Section {
                    Toggle("Raw capture for computer", isOn: $rawCapture)
                    Toggle("4K photos", isOn: $raw4K).disabled(!rawCapture)
                    Link(destination: URL(string: "https://github.com/Darkdonald2/scanvas/releases/tag/studio")!) {
                        Label("Get Scanvas Studio for Mac or Windows", systemImage: "desktopcomputer")
                    }
                } header: { Text("Computer processing") } footer: {
                    Text("Space and Pipes scans also save every photo at full camera resolution with its LiDAR depth and exact camera position (about 6 photos a second, roughly 1–2 GB per 10 minutes). Send them from the scan's ⋯ menu to Scanvas Studio on a Mac or PC, which builds a much denser, sharper model. The phone then shows a quick coloured preview instead of making textures itself. 4K photos are sharper but larger, and need iPhone 12 Pro or newer.")
                }
                Section {
                    Toggle("Send raw scans automatically on Wi-Fi", isOn: $studioAutoSend)
                } footer: {
                    Text("What is sent: the raw photos, depth and camera positions of each Space or Pipes scan with raw capture, with its name, notes, place and pipe survey. Where: to Scanvas Studio on your own computer, over your local network only. Nothing is sent to the internet. It is sent when the scan finishes, as soon as Studio is found; a scan that can't be sent then is sent the next time Scanvas is open and finds Studio. Keep Scanvas open while it sends. Studio must be open on the same Wi-Fi, and the pairing code typed once in ⋯ › Send to computer. Off: Scanvas only offers \u{201C}Send now\u{201D} when Studio is open as a scan finishes.")
                }
                Section {
                    Toggle("Sharper textures (compact packing)", isOn: $compactTextures)
                    Toggle("Full-resolution photos", isOn: $fullResPhotos)
                    Toggle("Refine camera positions", isOn: $refineCameras)
                    Toggle("Clean mesh (remove floating bits)", isOn: $cleanMesh)
                    Toggle("Resume after leaving the app", isOn: $resumableProcessing)
                } header: { Text("Processing (testing)") } footer: {
                    Text("New processing steps you can switch on and off to compare. Each scan's ⋯ menu shows which ones it was made with. Resume after leaving the app: when a Space scan is finished, its data is saved first (a few seconds, and up to about 200 MB until processing is done), so processing can pick up from the last finished step if the app is closed. Processing continues if iOS allows it; otherwise it resumes when you open the scan. Off: keep the app open while processing, as before.")
                }
                // MARK: Plan H3: guide and privacy
                Section {
                    Button { showGuide = true } label: { Label("Show the guide again", systemImage: "questionmark.circle") }
                    Button { showPrivacy = true } label: { Label("Privacy policy", systemImage: "lock.shield") }
                    Link(destination: WelcomeGuide.privacyURL) { Label("Privacy policy online", systemImage: "safari") }
                } header: { Text("Help and privacy") } footer: {
                    Text("Scanvas has no account, no analytics and no tracking. A scan leaves this device only when you send it to your own computer or share it.")
                }
                Section("About") {
                    LabeledContent("Version", value: Self.versionText)
                    Text("Scanvas is free: unlimited scans and every export format, with no account and no subscription. Scans stay on your device.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        // Plan H3.
        .sheet(isPresented: $showGuide) { WelcomeGuideView() }
        .sheet(isPresented: $showPrivacy) { PrivacyPolicyView() }
    }

    /// Plan H4: "1.1.0 (42)": the marketing version from project.yml and the build number (TestFlight's run number).
    static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
