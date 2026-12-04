import Foundation

/// Which projects the home screen shows by folder (plan E1).
enum FolderFilter: Hashable {
    case all
    /// Projects that are in no folder.
    case unfiled
    case named(String)
}

/// Search and folder rules for the home screen (plan E1). Foundation only, so Tests/Project checks it.
enum ProjectLibrary {
    /// Options for every text comparison here: "cafe" finds "Café", "SITE" finds "site".
    static let looseCompare: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// Trimmed text, or nil when nothing is left.
    static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A folder name as stored: one line, trimmed, nil when empty. If a folder with the same name apart from
    /// case and accents already exists, its spelling is used, so "site a" joins "Site A" instead of making a twin.
    static func folderName(_ text: String?, existing: [String]) -> String? {
        guard let cleaned = clean(text) else { return nil }
        let parts = cleaned.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let name = parts.joined(separator: " ")
        for folder in existing where folder.compare(name, options: looseCompare) == .orderedSame {
            return folder
        }
        return name
    }

    /// Every folder used by at least one project, once each, in Finder order ("Site 2" before "Site 10").
    static func folders(in projects: [ScanProject]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for project in projects {
            guard let folder = clean(project.folder), !seen.contains(folder) else { continue }
            seen.insert(folder)
            out.append(folder)
        }
        return out.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// True when every word of `query` appears in the name, notes, place or folder (each word may match a
    /// different one). An empty query matches everything.
    static func matches(_ project: ScanProject, query: String) -> Bool {
        let words = query.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        if words.isEmpty { return true }
        let fields: [String] = [project.name, project.notes ?? "", project.place ?? "", project.folder ?? ""]
        for word in words {
            let w = String(word)
            let found = fields.contains { $0.range(of: w, options: looseCompare) != nil }
            if !found { return false }
        }
        return true
    }

    static func isIn(_ project: ScanProject, _ filter: FolderFilter) -> Bool {
        switch filter {
        case .all:
            return true
        case .unfiled:
            return clean(project.folder) == nil
        case .named(let name):
            return clean(project.folder) == name
        }
    }

    /// The projects to show, in the order given (the store's order is kept).
    static func filter(_ projects: [ScanProject], folder: FolderFilter, query: String) -> [ScanProject] {
        projects.filter { isIn($0, folder) && matches($0, query: query) }
    }

    /// The projects in folder `old`, moved to folder `new` (renaming a folder). Empty when nothing changes.
    /// `new` joins an existing folder of the same name (apart from case and accents), so two folders can be merged.
    static func renamingFolder(_ old: String, to new: String, in projects: [ScanProject]) -> [ScanProject] {
        guard let typed = clean(new), typed != old else { return [] }
        let others = folders(in: projects).filter { $0 != old }
        guard let target = folderName(typed, existing: others), target != old else { return [] }
        var changed: [ScanProject] = []
        for project in projects where clean(project.folder) == old {
            var p = project
            p.folder = target
            changed.append(p)
        }
        return changed
    }
}
