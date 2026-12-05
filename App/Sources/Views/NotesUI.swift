import SwiftUI
import PhotosUI
import UIKit
import ImageIO
import simd

/// A note open in the editor sheet: an existing one, or a new one not saved yet.
struct NoteDraft: Identifiable {
    var note: PinnedNote
    var isNew: Bool
    var id: UUID { note.id }
}

/// What the editor did with the note's photo.
enum NotePhotoChange {
    case keep
    case replace(UIImage)
    case remove
}

/// Pinned notes of one open project (plan F1): the list in `notes.json`, "Add note" mode, the note being edited
/// and what the 3D viewer should draw. Used from SwiftUI and the viewer's tap handler, both on the main thread.
final class NoteSession: ObservableObject {
    @Published private(set) var notes: [PinnedNote] = []
    @Published private(set) var adding = false
    @Published private(set) var focusedID: UUID?
    @Published private(set) var focus: NoteFocus?
    @Published var editing: NoteDraft?
    @Published var showList = false
    @Published var errorMessage: String?

    /// The project folder; `notes.json` and `Notes/` live in it.
    private(set) var folder: URL?

    /// Reads `notes.json`; a missing or unreadable file gives an empty list.
    func load(folder: URL) {
        self.folder = folder
        let list = PinnedNoteFile.load(folder.appendingPathComponent(ProjectFile.pinnedNotes))
        if list != notes { notes = list }
    }

    func setAdding(_ on: Bool) {
        guard on != adding else { return }
        adding = on
    }

    func toggleAdding() { setAdding(!adding) }

    /// The number shown on a note's pin and in the list and report: its place in creation order.
    func number(of id: UUID) -> Int {
        (notes.firstIndex { $0.id == id } ?? notes.count) + 1
    }

    /// Everything the viewer needs. The closures hold the session weakly.
    func layer() -> NoteLayer {
        var pins: [NotePin] = []
        for (i, n) in notes.enumerated() {
            pins.append(NotePin(id: n.id, position: n.position, number: i + 1, colour: n.severity.rgb,
                                highlighted: n.id == focusedID))
        }
        var layer = NoteLayer(pins: pins, adding: adding, focus: focus)
        layer.onAdd = { [weak self] point, normal in self?.begin(at: point, normal: normal) }
        layer.onOpen = { [weak self] id in self?.open(id) }
        return layer
    }

    /// A tap in "Add note" mode: opens the editor for a new note there. "Add note" mode ends.
    func begin(at point: SIMD3<Float>, normal: SIMD3<Float>) {
        let note = PinnedNote(position: point, normal: normal)
        setAdding(false)
        editing = NoteDraft(note: note, isNew: true)
    }

    func open(_ id: UUID) {
        guard let n = notes.first(where: { $0.id == id }) else { return }
        editing = NoteDraft(note: n, isNew: false)
    }

    /// Where a note's photo is (nil when it has none).
    func photoURL(_ note: PinnedNote) -> URL? {
        guard let folder, let name = note.photo, PinnedNote.isPlainFileName(name) else { return nil }
        return folder.appendingPathComponent(ProjectFile.notePhotos, isDirectory: true).appendingPathComponent(name)
    }

    /// Saves a new or edited note and its photo. Main thread.
    func save(_ note: PinnedNote, photo: NotePhotoChange) {
        guard let folder else { return }
        var n = note
        let dir = folder.appendingPathComponent(ProjectFile.notePhotos, isDirectory: true)
        let name = PinnedNote.photoFileName(for: n.id)
        let url = dir.appendingPathComponent(name)
        switch photo {
        case .keep:
            break
        case .replace(let image):
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                guard let data = image.jpegData(compressionQuality: 0.85) else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: url, options: .atomic)
                n.photo = name
            } catch {
                errorMessage = String(localized: "The photo could not be saved: \(error.localizedDescription)")
            }
        case .remove:
            if let old = photoURL(n) { try? FileManager.default.removeItem(at: old) }
            n.photo = nil
        }
        if let i = notes.firstIndex(where: { $0.id == n.id }) {
            if notes[i] != n { notes[i] = n }
        } else {
            notes.append(n)
        }
        persist()
    }

    func delete(_ id: UUID) {
        guard let n = notes.first(where: { $0.id == id }) else { return }
        if let url = photoURL(n) { try? FileManager.default.removeItem(at: url) }
        notes.removeAll { $0.id == id }
        if focusedID == id { focusedID = nil }
        persist()
    }

    /// Highlights the pin and turns the camera toward it.
    func select(_ id: UUID) {
        guard let n = notes.first(where: { $0.id == id }) else { return }
        if focusedID != id { focusedID = id }
        let token = (focus?.token ?? 0) + 1
        focus = NoteFocus(point: n.position, normal: n.normal, token: token)
    }

    private func persist() {
        guard let folder else { return }
        do {
            try PinnedNoteFile.save(notes, to: folder.appendingPathComponent(ProjectFile.pinnedNotes))
        } catch {
            errorMessage = String(localized: "The notes could not be saved: \(error.localizedDescription)")
        }
    }
}

/// Photo resizing for notes: at most 2048 px on the long side.
enum NotePhoto {
    static let maxPixel = 2048

    /// Decodes image data straight to a smaller picture (upright), without holding the full-size one.
    static func downscaled(_ data: Data, maxPixel: Int = NotePhoto.maxPixel) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                        kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// A camera photo redrawn upright at most `maxPixel` on its long side.
    static func downscaled(_ image: UIImage, maxPixel: Int = NotePhoto.maxPixel) -> UIImage? {
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        let long = max(w, h)
        guard long > 0 else { return nil }
        let k = min(1, CGFloat(maxPixel) / long)
        let size = CGSize(width: max(1, (w * k).rounded()), height: max(1, (h * k).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

// MARK: Viewer controls

/// The notes list button and the "Add note" switch, for the viewer's bottom bar. Turning "Add note" on stops
/// measuring (the detail page also stops "Add note" when the ruler is turned on).
struct NoteButtons: View {
    @ObservedObject var session: NoteSession
    @ObservedObject var measure: MeasureSession
    /// False where the notes list is reached from the page's ⋯ menu instead (a crowded bottom bar).
    var showsList = true

    var body: some View {
        HStack(spacing: 10) {
            if showsList {
                Button { session.showList = true } label: {
                    Image(systemName: "note.text").padding(10)
                        .background(Color(white: 0.2), in: Circle())
                        .foregroundStyle(Color.white)
                }
                .accessibilityLabel("Notes")
            }
            Button {
                if !session.adding && measure.measuring { measure.toggleMeasuring() }
                session.toggleAdding()
            } label: {
                Image(systemName: "mappin.and.ellipse").padding(10)
                    .background(session.adding ? Color.accentColor : Color(white: 0.2), in: Circle())
                    .foregroundStyle(session.adding ? Color.black : Color.white)
            }
            .accessibilityLabel("Add note")
        }
    }
}

/// Above the viewer's bottom bar in "Add note" mode.
struct NoteAddBar: View {
    @ObservedObject var session: NoteSession

    var body: some View {
        HStack(spacing: 8) {
            Text("Tap the model where the note belongs")
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
            Button { session.setAdding(false) } label: {
                Text("Cancel").font(.callout.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(white: 0.2), in: Capsule())
                    .foregroundStyle(Color.white)
            }
        }
    }
}

/// Small coloured severity label.
struct SeverityTag: View {
    let severity: NoteSeverity

    var body: some View {
        Text(LocalizedStringKey(severity.title))
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(severityColour(severity), in: Capsule())
            .foregroundStyle(Color.white)
    }
}

func severityColour(_ s: NoteSeverity) -> Color {
    let c = s.rgb
    return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
}

/// The numbered round badge used in the list.
struct NoteBadge: View {
    let number: Int
    let severity: NoteSeverity

    var body: some View {
        Text(String(number))
            .font(.caption.weight(.bold)).monospacedDigit()
            .foregroundStyle(Color.white)
            .frame(width: 26, height: 26)
            .background(severityColour(severity), in: Circle())
    }
}

// MARK: Editor

/// View, edit or delete one note; also used for a new note right after tapping the model.
struct NoteEditorSheet: View {
    @ObservedObject var session: NoteSession
    let draft: NoteDraft
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var text = ""
    @State private var severity: NoteSeverity = .info
    @State private var photoChange: NotePhotoChange = .keep
    @State private var preview: UIImage?
    @State private var pickerItem: PhotosPickerItem?
    @State private var showCamera = false
    @State private var loadingPhoto = false
    @State private var confirmDelete = false
    @State private var filled = false

    private var cameraAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                    TextField("What did you find?", text: $text, axis: .vertical)
                        .lineLimit(3...10)
                }
                Section("Severity") {
                    Picker("Severity", selection: $severity) {
                        ForEach(NoteSeverity.allCases, id: \.self) { Text(LocalizedStringKey($0.title)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                photoSection
                if !draft.isNew {
                    Section {
                        LabeledContent("Added", value: draft.note.date.formatted(date: .abbreviated, time: .shortened))
                        Button("Delete note", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .navigationTitle(draft.isNew ? "New note" : "Note \(session.number(of: draft.note.id))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveAndClose() }.bold().disabled(loadingPhoto)
                }
            }
            .confirmationDialog("Delete this note?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    session.delete(draft.note.id)
                    dismiss()
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker { image in
                    showCamera = false
                    if let image { usePhoto(image) }
                }
                .ignoresSafeArea()
            }
            .onChange(of: pickerItem) { _, item in
                if let item { loadPicked(item) }
            }
            .onAppear(perform: fill)
        }
    }

    @ViewBuilder private var photoSection: some View {
        Section("Photo") {
            if loadingPhoto {
                HStack { ProgressView(); Text("Preparing photo…").foregroundStyle(.secondary) }
            } else if let preview {
                Image(uiImage: preview).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 220)
            }
            if cameraAvailable {
                Button { showCamera = true } label: { Label("Take photo", systemImage: "camera") }
            }
            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label("Choose from library", systemImage: "photo.on.rectangle")
            }
            if preview != nil {
                Button(role: .destructive) {
                    preview = nil
                    photoChange = .remove
                } label: { Label("Remove photo", systemImage: "trash") }
            }
        }
    }

    /// Fills the fields once from the draft, and loads an existing photo off the main thread.
    private func fill() {
        guard !filled else { return }
        filled = true
        title = draft.note.title
        text = draft.note.text
        severity = draft.note.severity
        guard let url = session.photoURL(draft.note) else { return }
        loadingPhoto = true
        Task {
            let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return NotePhoto.downscaled(data, maxPixel: 1024)
            }.value
            loadingPhoto = false
            if case .keep = photoChange { preview = image }
        }
    }

    private func usePhoto(_ image: UIImage) {
        loadingPhoto = true
        Task {
            let small = await Task.detached(priority: .userInitiated) { NotePhoto.downscaled(image) }.value
            loadingPhoto = false
            guard let small else { return }
            preview = small
            photoChange = .replace(small)
        }
    }

    private func loadPicked(_ item: PhotosPickerItem) {
        loadingPhoto = true
        Task {
            let data = try? await item.loadTransferable(type: Data.self)
            let small: UIImage? = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let data else { return nil }
                return NotePhoto.downscaled(data)
            }.value
            loadingPhoto = false
            pickerItem = nil
            guard let small else {
                session.errorMessage = String(localized: "That photo could not be read.")
                return
            }
            preview = small
            photoChange = .replace(small)
        }
    }

    private func saveAndClose() {
        var n = draft.note
        n.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        n.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        n.severity = severity
        session.save(n, photo: photoChange)
        dismiss()
    }
}

/// The system camera, for one photo. `onDone` gets nil when cancelled and is called once; the caller closes the
/// cover by clearing its flag (SwiftUI dismisses the picker). Where there is no camera (the button is hidden then,
/// but the cover could still be asked for) the photo library is shown instead, since presenting a camera picker
/// without a camera raises an exception. Main thread.
struct CameraPicker: UIViewControllerRepresentable {
    var onDone: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            picker.sourceType = .camera
        } else {
            picker.sourceType = .photoLibrary
        }
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {
        context.coordinator.onDone = onDone
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var onDone: (UIImage?) -> Void
        private var finished = false
        init(onDone: @escaping (UIImage?) -> Void) { self.onDone = onDone }

        private func finish(_ image: UIImage?) {
            guard !finished else { return }
            finished = true
            onDone(image)
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }
    }
}

// MARK: List

/// Every pinned note: tap to show it in 3D, swipe to edit or delete. Also makes the inspection report (plan F2).
struct NotesListSheet: View {
    @ObservedObject var session: NoteSession
    let project: ScanProject
    let units: UnitSystem
    @Environment(\.dismiss) private var dismiss
    @State private var editing: NoteDraft?
    @State private var reportWorking = false
    @State private var reportStatus = ""
    @State private var reportFiles: [URL] = []
    @State private var sharingReport = false
    @State private var reportError: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if session.notes.isEmpty {
                        Text("No notes yet. Tap the pin button, then tap the model where the note belongs.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(session.notes.enumerated()), id: \.element.id) { i, n in
                        row(n, number: i + 1)
                    }
                } footer: {
                    if !session.notes.isEmpty { Text("Tap one to show it in the 3D view. Swipe left to edit or delete.") }
                }
                if InspectionReport.supports(project.kind) {
                    Section {
                        Button { makeReport() } label: {
                            Label("Inspection report", systemImage: "doc.richtext")
                        }
                        .disabled(reportWorking || session.folder == nil)
                    } footer: {
                        Text("A PDF with every note, its photo and a close-up of the model, the saved measurements and the quantities. Also under Export.")
                    }
                }
            }
            .navigationTitle("Notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $editing) { draft in
                NoteEditorSheet(session: session, draft: draft)
            }
            .sheet(isPresented: $sharingReport) { ShareSheet(items: reportFiles) }
            .overlay {
                if reportWorking {
                    VStack(spacing: 12) { ProgressView(); Text(reportStatus).font(.callout) }
                        .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .alert("Report failed", isPresented: Binding(get: { reportError != nil }, set: { if !$0 { reportError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(reportError ?? "") }
        }
    }

    /// Writes the inspection report through the exporter (same file and place as Export › Inspection report) and
    /// offers it to share. The work runs off the main thread.
    private func makeReport() {
        guard let folder = session.folder, !reportWorking else { return }
        reportWorking = true
        reportStatus = String(localized: "Preparing…")
        var options = ExportOptions()
        options.displayUnits = units
        let project = self.project
        Task.detached(priority: .userInitiated) {
            do {
                let urls = try Exporter.export(project: project, folder: folder, formats: [.inspectionPDF],
                                               options: options) { s in
                    Task { @MainActor in reportStatus = s }
                }
                await MainActor.run {
                    reportWorking = false
                    reportFiles = urls
                    if !urls.isEmpty { sharingReport = true }
                }
            } catch {
                let message = error.localizedDescription
                await MainActor.run {
                    reportWorking = false
                    reportError = message
                }
            }
        }
    }

    private func row(_ n: PinnedNote, number: Int) -> some View {
        Button {
            session.select(n.id)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                NoteBadge(number: number, severity: n.severity)
                VStack(alignment: .leading, spacing: 2) {
                    Text(n.displayTitle(number: number)).foregroundStyle(.primary).lineLimit(1)
                    Text(n.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if n.photo != nil {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
                SeverityTag(severity: n.severity)
                if n.id == session.focusedID {
                    Image(systemName: "eye").foregroundStyle(Color.orange)
                }
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { session.delete(n.id) } label: { Label("Delete", systemImage: "trash") }
            Button { editing = NoteDraft(note: n, isNew: false) } label: { Label("Edit", systemImage: "pencil") }
                .tint(.blue)
        }
        .contextMenu {
            Button { editing = NoteDraft(note: n, isNew: false) } label: { Label("Edit", systemImage: "pencil") }
            Button(role: .destructive) { session.delete(n.id) } label: { Label("Delete", systemImage: "trash") }
        }
    }
}
