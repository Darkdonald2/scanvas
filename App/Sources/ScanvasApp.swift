import SwiftUI

@main
struct ScanvasApp: App {
    @StateObject private var store = ProjectStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Plan E2: BGTaskScheduler needs the launch handler registered before the app finishes launching.
        BackgroundProcessing.register()
    }

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(store)
                .tint(Color.accentColor)
                .firstRunGuide()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                ProcessingCenter.shared.appBecameActive()
                StudioAutoSend.shared.appBecameActive()
            case .background:
                ProcessingCenter.shared.appWentToBackground()
                StudioAutoSend.shared.appWentToBackground()
            default: break
            }
        }
    }
}
