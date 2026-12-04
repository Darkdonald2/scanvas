import Foundation
import simd

/// What a saved measurement measures.
enum SavedMeasurementKind: String, Codable, CaseIterable {
    case distance   // straight line between two tapped points
    case height     // floor point straight below to ceiling point straight above one tapped point
}

/// One measurement saved in a project's `measurements.json`.
/// `a` and `b` are in the model's own stored coordinates (metres, Y up), the same space as `mesh.bin`,
/// `textured.bin` and the room plan's 3D meshes, so they line up again whenever the scan is reopened.
/// For a height, `a` is the floor point and `b` the ceiling point.
struct SavedMeasurement: Codable, Identifiable, Equatable {
    var id: UUID
    var a: SIMD3<Float>
    var b: SIMD3<Float>
    var label: String?
    var kind: SavedMeasurementKind

    init(id: UUID = UUID(), a: SIMD3<Float>, b: SIMD3<Float>, label: String? = nil, kind: SavedMeasurementKind = .distance) {
        self.id = id
        self.a = a
        self.b = b
        self.label = label
        self.kind = kind
    }

    /// Length in metres.
    var length: Float { simd_distance(a, b) }

    /// The label, or a default name such as "Distance 3" when there is none.
    func title(number: Int) -> String {
        let trimmed = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (kind == .height ? "Height " : "Distance ") + String(number)
    }

    private enum CodingKeys: String, CodingKey { case id, a, b, label, kind }

    /// Tolerant reading: a missing id gets a new one, a missing or unknown kind counts as a distance.
    /// `a` and `b` are required (as [x, y, z]).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        a = try Self.point(c, .a)
        b = try Self.point(c, .b)
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        let raw = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? nil
        kind = raw.flatMap { SavedMeasurementKind(rawValue: $0) } ?? .distance
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode([a.x, a.y, a.z], forKey: .a)
        try c.encode([b.x, b.y, b.z], forKey: .b)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encode(kind, forKey: .kind)
    }

    private static func point(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> SIMD3<Float> {
        let v = try c.decode([Float].self, forKey: key)
        guard v.count == 3, v.allSatisfy({ $0.isFinite }) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "expected [x, y, z]")
        }
        return SIMD3<Float>(v[0], v[1], v[2])
    }
}

/// Reading and writing `measurements.json` (a JSON array of `SavedMeasurement`).
enum SavedMeasurementFile {
    /// Skips entries it cannot read instead of failing the whole list.
    private struct Lenient: Decodable {
        let value: SavedMeasurement?
        init(from decoder: Decoder) throws { value = try? SavedMeasurement(from: decoder) }
    }

    /// The saved measurements in `data`; an empty list when the data is not a JSON array.
    static func decode(_ data: Data) -> [SavedMeasurement] {
        guard let items = try? JSONDecoder().decode([Lenient].self, from: data) else { return [] }
        return items.compactMap { $0.value }
    }

    static func encode(_ list: [SavedMeasurement]) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(list)
    }

    /// The measurements in `url`; empty when the file is missing or unreadable.
    static func load(_ url: URL) -> [SavedMeasurement] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return decode(data)
    }

    static func save(_ list: [SavedMeasurement], to url: URL) throws {
        let data = try encode(list)
        try data.write(to: url, options: .atomic)
    }
}
