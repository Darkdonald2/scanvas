import Foundation
import simd

/// How serious a pinned note is (plan F1). Stored as its raw text in `notes.json`.
enum NoteSeverity: String, Codable, CaseIterable {
    case info, minor, major

    var title: String {
        switch self {
        case .info: return "Info"
        case .minor: return "Minor"
        case .major: return "Major"
        }
    }

    /// Pin and tag colour, 0…1: blue, amber, red. Shared by the 3D viewer and the PDF report.
    var rgb: SIMD3<Float> {
        switch self {
        case .info: return SIMD3<Float>(0.04, 0.48, 1.0)
        case .minor: return SIMD3<Float>(1.0, 0.68, 0.0)
        case .major: return SIMD3<Float>(0.9, 0.16, 0.14)
        }
    }
}

/// One note pinned to the model, saved in a project's `notes.json` (plan F1).
/// `position` is in the model's own stored coordinates (metres, Y up), the same space as saved measurements
/// (`SavedMeasurement`), so pins line up again whenever the scan is reopened. `normal` is the surface normal at
/// that point, turned toward the side the note was added from (zero when unknown). `photo` is a file name inside
/// the project's `Notes/` folder.
struct PinnedNote: Codable, Identifiable, Equatable {
    var id: UUID
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
    var title: String
    var text: String
    var severity: NoteSeverity
    var photo: String?
    var date: Date

    init(id: UUID = UUID(), position: SIMD3<Float>, normal: SIMD3<Float> = .zero, title: String = "", text: String = "",
         severity: NoteSeverity = .info, photo: String? = nil, date: Date = PinnedNote.now()) {
        self.id = id
        self.position = position
        self.normal = normal
        self.title = title
        self.text = text
        self.severity = severity
        self.photo = photo
        self.date = date
    }

    /// The current time to the whole second, so a note reads back exactly as it was written (ISO 8601 seconds).
    static func now() -> Date {
        let t = Date().timeIntervalSince1970
        return Date(timeIntervalSince1970: t.rounded(.down))
    }

    /// The title, or "Note 3" when it is empty.
    func displayTitle(number: Int) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return "Note " + String(number)
    }

    /// The photo's file name for a note: `<id>.jpg` (inside the project's `Notes/` folder).
    static func photoFileName(for id: UUID) -> String { id.uuidString + ".jpg" }

    /// True for a plain file name (no folders, not "." or ".."), so a damaged file can't point outside `Notes/`.
    static func isPlainFileName(_ name: String) -> Bool {
        if name.isEmpty || name == "." || name == ".." { return false }
        return !name.contains("/") && !name.contains("\\")
    }

    private enum CodingKeys: String, CodingKey { case id, position, normal, title, text, severity, photo, date }

    /// Tolerant reading: only `position` is required. A missing id gets a new one, a missing or bad normal is zero,
    /// missing text is empty, an unknown severity is Info, a photo that is not a plain file name is dropped, and a
    /// missing or unreadable date becomes the time it was read.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        position = try Self.point(c, .position)
        normal = (try? Self.point(c, .normal)) ?? .zero
        let titleText: String? = try? c.decodeIfPresent(String.self, forKey: .title)
        title = titleText ?? ""
        let bodyText: String? = try? c.decodeIfPresent(String.self, forKey: .text)
        text = bodyText ?? ""
        let raw = (try? c.decodeIfPresent(String.self, forKey: .severity)) ?? nil
        severity = raw.flatMap { NoteSeverity(rawValue: $0) } ?? .info
        let file = (try? c.decodeIfPresent(String.self, forKey: .photo)) ?? nil
        photo = file.flatMap { Self.isPlainFileName($0) ? $0 : nil }
        let dateText = (try? c.decodeIfPresent(String.self, forKey: .date)) ?? nil
        date = dateText.flatMap { Self.parseDate($0) } ?? Self.now()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode([position.x, position.y, position.z], forKey: .position)
        try c.encode([normal.x, normal.y, normal.z], forKey: .normal)
        try c.encode(title, forKey: .title)
        try c.encode(text, forKey: .text)
        try c.encode(severity, forKey: .severity)
        try c.encodeIfPresent(photo, forKey: .photo)
        try c.encode(Self.formatDate(date), forKey: .date)
    }

    /// ISO 8601 with time zone, whole seconds ("2026-12-05T09:30:00Z").
    static func formatDate(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    /// Reads ISO 8601 with or without fractional seconds.
    static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    private static func point(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> SIMD3<Float> {
        let v = try c.decode([Float].self, forKey: key)
        guard v.count == 3, v.allSatisfy({ $0.isFinite }) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "expected [x, y, z]")
        }
        return SIMD3<Float>(v[0], v[1], v[2])
    }
}

/// Reading and writing `notes.json` (a JSON array of `PinnedNote`), in the same tolerant way as
/// `SavedMeasurementFile`.
enum PinnedNoteFile {
    /// Skips entries it cannot read instead of failing the whole list.
    private struct Lenient: Decodable {
        let value: PinnedNote?
        init(from decoder: Decoder) throws { value = try? PinnedNote(from: decoder) }
    }

    /// The notes in `data`; an empty list when the data is not a JSON array.
    static func decode(_ data: Data) -> [PinnedNote] {
        guard let items = try? JSONDecoder().decode([Lenient].self, from: data) else { return [] }
        return items.compactMap { $0.value }
    }

    static func encode(_ list: [PinnedNote]) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(list)
    }

    /// The notes in `url`; empty when the file is missing or unreadable.
    static func load(_ url: URL) -> [PinnedNote] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return decode(data)
    }

    static func save(_ list: [PinnedNote], to url: URL) throws {
        let data = try encode(list)
        try data.write(to: url, options: .atomic)
    }
}
