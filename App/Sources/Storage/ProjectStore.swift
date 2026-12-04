import Foundation
import SwiftUI

/// Keeps every scan in Documents/Scans/<id>/ and exports in Documents/Exports/ (both visible in the Files app).
@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var projects: [ScanProject] = []

    nonisolated static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    nonisolated static var scansRoot: URL { documents.appendingPathComponent("Scans", isDirectory: true) }
    nonisolated static var exportsRoot: URL { documents.appendingPathComponent("Exports", isDirectory: true) }

    /// Posted (any thread) when project files were changed outside the store, e.g. by background processing
    /// (plan E2). The store reloads its list on the main queue.
    nonisolated static let changed = Notification.Name("ScanvasProjectsChanged")
    private var observer: NSObjectProtocol?

    init() {
        reload()
        observer = NotificationCenter.default.addObserver(forName: Self.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
    }

    /// project.json of a scan, read straight from disk. Any thread.
    nonisolated static func readInfo(_ id: UUID) -> ScanProject? {
        let url = folder(for: id).appendingPathComponent(ProjectFile.info)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ScanProject.self, from: data)
    }

    /// Writes project.json into the scan's existing folder (never creates it, so a scan deleted meanwhile stays
    /// deleted) and tells the store to reload. Any thread.
    nonisolated static func writeInfo(_ project: ScanProject) throws {
        let dir = folder(for: project.id)
        guard FileManager.default.fileExists(atPath: dir.path) else { throw CocoaError(.fileNoSuchFile) }
        let data = try JSONEncoder().encode(project)
        try data.write(to: dir.appendingPathComponent(ProjectFile.info), options: .atomic)
        NotificationCenter.default.post(name: changed, object: nil)
    }

    func folder(for project: ScanProject) -> URL { Self.folder(for: project.id) }

    nonisolated static func folder(for id: UUID) -> URL {
        scansRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func url(_ file: String, in project: ScanProject) -> URL { folder(for: project).appendingPathComponent(file) }

    func has(_ file: String, in project: ScanProject) -> Bool {
        FileManager.default.fileExists(atPath: url(file, in: project).path)
    }

    func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.scansRoot, withIntermediateDirectories: true)
        var dirs = (try? fm.contentsOfDirectory(at: Self.scansRoot, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        // Clean up leftovers of scans that never finished saving (app closed mid-processing, failed save).
        dirs.removeAll { dir in
            guard !fm.fileExists(atPath: dir.appendingPathComponent(ProjectFile.info).path) else { return false }
            let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            guard Date().timeIntervalSince(modified) > 3600 else { return false }
            try? fm.removeItem(at: dir)
            return true
        }
        projects = dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(ProjectFile.info)) else { return nil }
            return try? JSONDecoder().decode(ScanProject.self, from: data)
        }
        .sorted { $0.created > $1.created }
    }

    /// Creates the folder for a new project; the caller fills it, then calls `save`.
    func makeFolder(for project: ScanProject) throws -> URL {
        let dir = folder(for: project)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func save(_ project: ScanProject) {
        writeInfo(project)
        reload()
    }

    /// Writes project.json without reloading the list.
    private func writeInfo(_ project: ScanProject) {
        do {
            let dir = try makeFolder(for: project)
            let data = try JSONEncoder().encode(project)
            try data.write(to: dir.appendingPathComponent(ProjectFile.info), options: .atomic)
        } catch {
            print("Save failed: \(error)")
        }
    }

    // MARK: Folders, notes, place (plan E1)

    /// The saved project with this id, as it is now (detail pages may hold an older copy).
    func project(_ id: UUID) -> ScanProject? { projects.first { $0.id == id } }

    /// Every folder in use, in Finder order.
    var folders: [String] { ProjectLibrary.folders(in: projects) }

    /// Saves notes, place and folder onto the current saved copy of the project, so nothing else on it (name,
    /// summary) is overwritten with an older value. Empty text is stored as nil. Main thread.
    func updateInfo(_ id: UUID, notes: String?, place: String?, folder: String?) {
        guard let old = project(id) else { return }
        var p = old
        p.notes = ProjectLibrary.clean(notes)
        p.place = ProjectLibrary.clean(place)
        p.folder = ProjectLibrary.folderName(folder, existing: folders)
        guard p != old else { return }
        save(p)
    }

    /// Puts a project in a folder (nil or empty: in no folder). Main thread.
    func setFolder(_ folder: String?, for id: UUID) {
        guard let old = project(id) else { return }
        var p = old
        p.folder = ProjectLibrary.folderName(folder, existing: folders)
        guard p != old else { return }
        save(p)
    }

    /// Renames a folder by rewriting it on every project in it (or merges it into a folder of that name).
    /// Main thread.
    func renameFolder(_ old: String, to new: String) {
        let changed = ProjectLibrary.renamingFolder(old, to: new, in: projects)
        guard !changed.isEmpty else { return }
        for p in changed { writeInfo(p) }
        reload()
    }

    func rename(_ project: ScanProject, to name: String) {
        var p = project
        p.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? project.name : name
        save(p)
    }

    func delete(_ project: ScanProject) {
        // Plan E2: a run still processing this scan stops at its next step (its files are gone).
        ProcessingCenter.shared.requestStop(project.id)
        try? FileManager.default.removeItem(at: folder(for: project))
        reload()
    }

    func nextName(for kind: ScanKind) -> String {
        let n = projects.filter { $0.kind == kind }.count + 1
        return "\(kind.title) \(n)"
    }

    func loadPlan(_ project: ScanProject) -> PlanModel? {
        guard let data = try? Data(contentsOf: url(ProjectFile.plan, in: project)) else { return nil }
        return try? JSONDecoder().decode(PlanModel.self, from: data)
    }

    func loadMesh(_ project: ScanProject) -> MeshData? {
        try? MeshData(contentsOf: url(ProjectFile.mesh, in: project))
    }

    /// Measurements saved in the 3D viewer; empty when there are none or the file can't be read.
    func loadMeasurements(_ project: ScanProject) -> [SavedMeasurement] {
        SavedMeasurementFile.load(url(ProjectFile.measurements, in: project))
    }

    func saveMeasurements(_ list: [SavedMeasurement], in project: ScanProject) {
        do {
            try SavedMeasurementFile.save(list, to: url(ProjectFile.measurements, in: project))
        } catch {
            print("Saving measurements failed: \(error)")
        }
    }
}
