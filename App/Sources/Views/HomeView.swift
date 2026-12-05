import SwiftUI
import RoomPlan
import RealityKit
import ARKit

enum CaptureMode: String, Identifiable {
    case room, space, object, photos, measure, pipes, panorama, tour
    var id: String { rawValue }
}

struct HomeView: View {
    @EnvironmentObject private var store: ProjectStore
    @State private var capture: CaptureMode?
    @State private var path: [ScanProject] = []
    @State private var showSettings = false
    @State private var unsupported: String?
    @State private var unfinished = ProcessingMonitor.unfinished
    // Plan E1: search and folders.
    @State private var search = ""
    @State private var folderFilter: FolderFilter = .all
    /// "New folder…": the project to move and the name being typed. The id is kept apart from the alert's
    /// flag, so it is still there when the alert's button runs.
    @State private var askNewFolder = false
    @State private var newFolderFor: UUID?
    @State private var newFolderName = ""
    /// "Rename folder…" on a filter chip: the folder and the name being typed.
    @State private var askFolderRename = false
    @State private var renamingFolder = ""
    @State private var folderRename = ""

    private let columns = [GridItem(.adaptive(minimum: 160), spacing: 14)]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    modes
                    if store.projects.isEmpty {
                        emptyState
                    } else {
                        Text("Your scans").font(.title3.bold()).padding(.top, 6)
                        if !store.folders.isEmpty { folderRow }
                        library
                    }
                }
                .padding()
            }
            .navigationTitle("Scanvas")
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search name, notes, place, folder")
            .onChange(of: store.folders) { _, folders in
                // A folder disappears when its last scan leaves it; show everything again then.
                if case .named(let name) = folderFilter, !folders.contains(name) { folderFilter = .all }
                if folders.isEmpty { folderFilter = .all }
            }
            .navigationDestination(for: ScanProject.self) { p in
                switch p.kind {
                case .pipe: PipeDetailView(project: p)
                case .panorama: PanoramaDetailView(project: p)
                case .tour: TourDetailView(project: p)
                default: ProjectDetailView(project: p)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .refreshable { store.reload() }
        }
        .fullScreenCover(item: $capture) { mode in
            Group {
                switch mode {
                case .room: RoomScanView(onSaved: open)
                case .space: MeshScanView(onSaved: open)
                case .object: ObjectCaptureFlowView(project: ScanProject(name: store.nextName(for: .object), kind: .object), onSaved: open)
                case .photos: PhotosTo3DView(onSaved: open)
                case .measure: MeasureView()
                case .pipes: PipeSurveyView(onSaved: open)
                case .panorama: PanoramaCaptureView(project: ScanProject(name: store.nextName(for: .panorama), kind: .panorama), onSaved: open)
                case .tour: TourCaptureView(project: ScanProject(name: store.nextName(for: .tour), kind: .tour), onSaved: open)
                }
            }
            .environmentObject(store)
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .alert("New folder", isPresented: $askNewFolder) {
            TextField("Folder name", text: $newFolderName)
            Button("Move") { if let id = newFolderFor { store.setFolder(newFolderName, for: id) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The scan is moved into it.") }
        .alert("Rename folder", isPresented: $askFolderRename) {
            TextField("Folder name", text: $folderRename)
            Button("Rename") { renameFolder() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Using the name of another folder puts both folders' scans together.") }
        .alert("Not available on this device", isPresented: Binding(get: { unsupported != nil }, set: { if !$0 { unsupported = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(unsupported ?? "") }
        .alert("The last scan didn't finish processing", isPresented: Binding(get: { unfinished != nil }, set: { if !$0 { unfinished = nil; ProcessingMonitor.end() } })) {
            Button("OK", role: .cancel) {}
        } message: { Text("The app closed while: \(unfinished ?? "")\n\nA Space scan can be continued from its page.") }
    }

    // MARK: Library (plan E1)

    /// The scans that match the search and folder filter, in the store's order (newest first).
    private var shown: [ScanProject] {
        ProjectLibrary.filter(store.projects, folder: folderFilter, query: search)
    }

    @ViewBuilder private var library: some View {
        let list = shown
        if list.isEmpty {
            Text(search.isEmpty ? "No scans in this folder." : "No scans match \u{201C}\(search)\u{201D}.")
                .font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.vertical, 30)
        } else {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(list) { p in
                    NavigationLink(value: p) { ProjectCard(project: p) }
                        .buttonStyle(.plain)
                        .contextMenu { projectMenu(p) }
                }
            }
        }
    }

    @ViewBuilder private func projectMenu(_ p: ScanProject) -> some View {
        Menu {
            ForEach(store.folders.filter { $0 != p.folder }, id: \.self) { name in
                Button(name) { store.setFolder(name, for: p.id) }
            }
            Button { newFolderName = ""; newFolderFor = p.id; askNewFolder = true } label: { Label("New folder…", systemImage: "folder.badge.plus") }
            if p.folder != nil {
                Button { store.setFolder(nil, for: p.id) } label: { Label("Remove from folder", systemImage: "folder.badge.minus") }
            }
        } label: { Label("Move to folder…", systemImage: "folder") }
        Button(role: .destructive) { store.delete(p) } label: { Label("Delete", systemImage: "trash") }
    }

    /// All, each folder, and "No folder". Shown only when at least one folder exists. Hold a folder to rename it.
    private var folderRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FolderChip(title: String(localized: "All"), symbol: nil, selected: folderFilter == .all) { folderFilter = .all }
                ForEach(store.folders, id: \.self) { name in
                    FolderChip(title: name, symbol: "folder", selected: folderFilter == .named(name)) { folderFilter = .named(name) }
                        .contextMenu {
                            Button { folderRename = name; renamingFolder = name; askFolderRename = true } label: { Label("Rename folder…", systemImage: "pencil") }
                        }
                }
                FolderChip(title: String(localized: "No folder"), symbol: nil, selected: folderFilter == .unfiled) { folderFilter = .unfiled }
            }
        }
    }

    private func renameFolder() {
        let old = renamingFolder
        guard !old.isEmpty else { return }
        let target = ProjectLibrary.folderName(folderRename, existing: store.folders.filter { $0 != old })
        store.renameFolder(old, to: folderRename)
        if folderFilter == .named(old), !store.folders.contains(old), let target { folderFilter = .named(target) }
    }

    private func open(_ project: ScanProject) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { path = [project] }
    }

    private var modes: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                ModeTile(title: "Room", subtitle: "Floor plans, walls, doors, furniture", icon: "square.split.bottomrightquarter", color: .green, unavailable: DeviceSupport.shortReason(.room)) {
                    start(.room)
                }
                ModeTile(title: "Space", subtitle: "Large areas as a colour 3D mesh", icon: "cube.transparent", color: .blue, unavailable: DeviceSupport.shortReason(.space)) {
                    start(.space)
                }
            }
            HStack(spacing: 12) {
                ModeTile(title: "Object", subtitle: "Guided photo capture → textured model", icon: "shippingbox", color: .orange, unavailable: DeviceSupport.shortReason(.object)) {
                    start(.object)
                }
                ModeTile(title: "Photos", subtitle: "Build a model from photos you took", icon: "photo.stack", color: .purple, unavailable: DeviceSupport.shortReason(.photos)) {
                    start(.photos)
                }
            }
            HStack(spacing: 12) {
                ModeTile(title: "Pipes", subtitle: "Trace drainage runs: lengths, falls, levels, photos", icon: "point.topleft.down.curvedto.point.bottomright.up", color: .cyan, unavailable: DeviceSupport.shortReason(.pipes)) {
                    start(.pipes)
                }
                ModeTile(title: "Measure", subtitle: "Tap-to-measure distances in AR", icon: "ruler", color: .pink, unavailable: DeviceSupport.shortReason(.measure)) {
                    start(.measure)
                }
            }
            HStack(spacing: 12) {
                ModeTile(title: "360 Photo", subtitle: "Guided photos stitched into a 360° panorama", icon: "pano", color: .yellow, unavailable: DeviceSupport.shortReason(.panorama)) {
                    start(.panorama)
                }
                ModeTile(title: "Tour", subtitle: "Linked 360s you can walk through, room to room", icon: "figure.walk", color: .mint, unavailable: DeviceSupport.shortReason(.tour)) {
                    start(.tour)
                }
            }
        }
    }

    /// Plan H2: modes this device can't run (no LiDAR) don't open the capture screen; the tile explains why.
    private func start(_ mode: CaptureMode) {
        if DeviceSupport.isSupported(mode) { capture = mode } else { unsupported = DeviceSupport.explanation(mode) }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "viewfinder").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("No scans yet").font(.headline)
            Text("Pick a mode above to start. Everything in Scanvas is free, with unlimited scans and exports.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 40)
    }
}

private struct FolderChip: View {
    var title: String
    var symbol: String?
    var selected: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.caption) }
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .foregroundStyle(selected ? Color.black : Color.primary)
            .background(selected ? Color.accentColor : Color(white: 0.16), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ModeTile: View {
    var title: LocalizedStringKey, subtitle: LocalizedStringKey, icon: String, color: Color
    var wide = false
    /// Plan H2: why this device can't run the mode (the tile is dimmed and shows it), or nil.
    var unavailable: String? = nil
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: wide ? .center : .top, spacing: 10) {
                Image(systemName: icon).font(.title2).foregroundStyle(unavailable == nil ? color : Color.secondary).frame(width: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    if let unavailable {
                        Text(unavailable).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                    } else {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                    }
                }
                .opacity(unavailable == nil ? 1 : 0.55)
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: wide ? 0 : 92, alignment: .topLeading)
            .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }
}

struct ProjectCard: View {
    @EnvironmentObject private var store: ProjectStore
    var project: ScanProject

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Color(white: 0.12)
                if let img = UIImage(contentsOfFile: store.url(ProjectFile.thumbnail, in: project).path) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: project.kind.symbol).font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .frame(height: 120).clipped()
            .clipShape(RoundedRectangle(cornerRadius: 12))
            HStack(spacing: 4) {
                Image(systemName: project.kind.symbol).font(.caption)
                Text(project.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            Text(project.created.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
