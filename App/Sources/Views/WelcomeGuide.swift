import SwiftUI
import WebKit

/// Plan H3. A three-page guide shown once on first launch (also to people updating from an older version, once),
/// and again from Settings › Show the guide again.
enum WelcomeGuide {
    /// Set as soon as the guide is shown, so it never appears on its own a second time.
    static let seenKey = "welcomeGuideSeen"
    /// The privacy policy on the repository's GitHub Pages site (docs/privacy.html). A copy is bundled in the app.
    static let privacyURL = URL(string: "https://darkdonald2.github.io/scanvas/privacy.html")!
}

extension View {
    /// Shows the guide once, on the first launch where nothing else is being shown at start.
    func firstRunGuide() -> some View { modifier(FirstRunGuideModifier()) }
}

private struct FirstRunGuideModifier: ViewModifier {
    @AppStorage(WelcomeGuide.seenKey) private var seen = false
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                // Home shows an alert at start when the last processing didn't finish; never stack the guide on
                // top of it (it then shows on a later launch).
                guard !seen, ProcessingMonitor.unfinished == nil else { return }
                seen = true
                showing = true
            }
            .sheet(isPresented: $showing) { WelcomeGuideView() }
    }
}

struct WelcomeGuideView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0

    var body: some View {
        NavigationStack {
            TabView(selection: $page) {
                modesPage.tag(0)
                lidarPage.tag(1)
                studioPage.tag(2)
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            .safeAreaInset(edge: .bottom) {
                Button {
                    if page < 2 { withAnimation { page += 1 } } else { dismiss() }
                } label: {
                    Text(page < 2 ? "Next" : "Got it").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            .navigationTitle("Welcome to Scanvas")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Skip") { dismiss() } }
            }
        }
    }

    // MARK: Pages

    private var modesPage: some View {
        guidePage(title: "What each mode is for", symbol: "square.grid.2x2") {
            ForEach(GuideMode.all) { m in
                row(symbol: m.icon, color: m.color, title: m.title, text: m.line)
            }
        }
    }

    private var lidarPage: some View {
        let hasLiDAR = DeviceSupport.hasLiDAR
        return guidePage(title: "Which modes need LiDAR", symbol: "sensor") {
            Text(hasLiDAR
                 ? "This device has a LiDAR sensor, so every mode works here."
                 : "This device has no LiDAR sensor. The modes marked below are shown dimmed on the home screen; the others work normally.")
                .font(.subheadline).foregroundStyle(.secondary)
            ForEach(GuideMode.all) { m in
                let ok = DeviceSupport.isSupported(m.mode)
                HStack(spacing: 12) {
                    Image(systemName: m.icon).foregroundStyle(m.color).frame(width: 28)
                    Text(m.title).font(.body.weight(.semibold))
                    Spacer()
                    if DeviceSupport.needsLiDAR(m.mode) {
                        Text("LiDAR").font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color(white: 0.2), in: Capsule())
                    }
                    Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
                        .foregroundStyle(ok ? Color.green : Color.secondary)
                        .accessibilityLabel(ok ? "Works on this device" : "Not on this device")
                }
            }
            Text("LiDAR is in iPhone 12 Pro and newer Pro models, and in recent iPad Pro models.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var studioPage: some View {
        guidePage(title: "Your scans stay with you", symbol: "lock.shield") {
            row(symbol: "iphone", color: .accentColor, title: "On this device",
                text: "Scans, photos and notes are saved on this device. There is no account, no analytics and no tracking.")
            row(symbol: "desktopcomputer", color: .blue, title: "Scanvas Studio (optional, free)",
                text: "A companion app for your Mac or Windows PC that builds denser, sharper models. You don't need it to use Scanvas.")
            row(symbol: "wifi", color: .mint, title: "Only when you send",
                text: "A scan leaves this device only when you send it to your own computer over your Wi-Fi, or share it yourself.")
        }
    }

    private func guidePage<Content: View>(title: LocalizedStringKey, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: symbol).font(.system(size: 40)).foregroundStyle(Color.accentColor)
                Text(title).font(.title2.bold())
                content()
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 60)
            .frame(maxWidth: .infinity)
        }
    }

    private func row(symbol: String, color: Color, title: LocalizedStringKey, text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(color).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// One line per mode for the guide (icons and colours match the home tiles).
private struct GuideMode: Identifiable {
    var mode: CaptureMode
    var title: LocalizedStringKey
    var icon: String
    var color: Color
    var line: LocalizedStringKey
    var id: String { mode.rawValue }

    static let all: [GuideMode] = [
        GuideMode(mode: .room, title: "Room", icon: "square.split.bottomrightquarter", color: .green,
                  line: "Floor plans with walls, doors and windows, for DXF, IFC and PDF."),
        GuideMode(mode: .space, title: "Space", icon: "cube.transparent", color: .blue,
                  line: "Any area as a photo-textured 3D mesh."),
        GuideMode(mode: .object, title: "Object", icon: "shippingbox", color: .orange,
                  line: "Walk around an object for a textured 3D model."),
        GuideMode(mode: .photos, title: "Photos", icon: "photo.stack", color: .purple,
                  line: "A 3D model from photos you already took."),
        GuideMode(mode: .pipes, title: "Pipes", icon: "point.topleft.down.curvedto.point.bottomright.up", color: .cyan,
                  line: "Trace drainage runs: lengths, falls, levels and photos."),
        GuideMode(mode: .measure, title: "Measure", icon: "ruler", color: .pink,
                  line: "Tap to measure distances in AR."),
        GuideMode(mode: .panorama, title: "360 Photo", icon: "pano", color: .yellow,
                  line: "Guided photos stitched into a 360° panorama."),
        GuideMode(mode: .tour, title: "Tour", icon: "figure.walk", color: .mint,
                  line: "Linked 360s you can walk through, room to room."),
    ]
}

/// The privacy policy, from the copy bundled in the app (works offline), with a link to the online version.
struct PrivacyPolicyView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let url = Bundle.main.url(forResource: "privacy", withExtension: "html") {
                    BundledPage(url: url)
                } else {
                    ContentUnavailableView("Privacy policy", systemImage: "lock.shield",
                                           description: Text("Scanvas keeps your scans on this device. Read the full policy online."))
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle("Privacy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) {
                    Link(destination: WelcomeGuide.privacyURL) { Image(systemName: "safari") }
                        .accessibilityLabel("Open online version")
                }
            }
        }
    }
}

/// A local HTML file in a web view. The policy has no links, so nothing navigates away from it.
private struct BundledPage: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.isOpaque = false
        web.backgroundColor = .clear
        web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}
}
