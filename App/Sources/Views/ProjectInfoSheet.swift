import SwiftUI

/// Notes, place and folder of a scan (plan E1). One sheet shared by every detail page. It reads the project from
/// the store by id when it opens and saves through `ProjectStore.updateInfo`, which applies the edits to the
/// current saved copy, so a page holding an older `ScanProject` value can't overwrite them.
struct ProjectInfoSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID

    @State private var notes = ""
    @State private var place = ""
    @State private var folder = ""
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Notes") {
                    TextField("Anything worth remembering about this scan", text: $notes, axis: .vertical)
                        .lineLimit(4...12)
                }
                Section {
                    TextField("For example: 12 High Street, 2nd floor", text: $place)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                } header: { Text("Place") } footer: {
                    Text("Typed by you. Scanvas doesn't use your location.")
                }
                Section {
                    HStack {
                        TextField("No folder", text: $folder)
                            .textInputAutocapitalization(.words)
                            .submitLabel(.done)
                        if !store.folders.isEmpty {
                            folderMenu
                        }
                    }
                } header: { Text("Folder") } footer: {
                    Text("Type a new folder name or pick one. Leave it empty to keep the scan out of folders.")
                }
            }
            .navigationTitle(store.project(projectID)?.name ?? String(localized: "Info"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.updateInfo(projectID, notes: notes, place: place, folder: folder)
                        dismiss()
                    }
                    .bold()
                }
            }
            .onAppear(perform: load)
        }
    }

    private var folderMenu: some View {
        Menu {
            ForEach(store.folders, id: \.self) { name in
                Button(name) { folder = name }
            }
            Button("No folder") { folder = "" }
        } label: {
            Image(systemName: "folder").padding(.leading, 6)
        }
        .accessibilityLabel("Pick a folder")
    }

    /// Fills the fields once, from the saved copy. Main thread.
    private func load() {
        guard !loaded, let p = store.project(projectID) else { return }
        loaded = true
        notes = p.notes ?? ""
        place = p.place ?? ""
        folder = p.folder ?? ""
    }
}

/// The "Info" entry for a detail page's ⋯ menu.
struct ProjectInfoMenuItem: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) { Label("Info: notes, place, folder", systemImage: "note.text") }
    }
}
