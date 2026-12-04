import Foundation

/// Streaming writer for the minimal single-scan ASTM E57 (E2807) point cloud: Cartesian X/Y/Z as doubles, RGB as
/// 8-bit integers, no compression. Foundation only (also compiled by Tests/E57/main.swift).
///
/// This is a line-for-line port of Tests/E57/e57_reference.py, the reference writer whose files were read back
/// by independent E57 readers (libE57Format through pye57 and MeshLab, and the Rust "e57" crate). The test checks
/// that this port writes byte-for-byte the same files as the reference. See that file for the layout:
/// 48-byte header, 1024-byte pages each ending with a big-endian CRC-32C of its first 1020 bytes, one
/// CompressedVector section at logical offset 48, the XML section after it, physical offsets / logical lengths.
///
/// Usage: init, `append` every point, then `finish()`. Points are written in packets as they come (at most
/// `recordsPerPacket` held in memory); page 0 (file header and section header) is rewritten at the end.
/// Not thread-safe: use one writer from one thread.
final class E57Writer {
    static let pageSize = 1024
    static let logicalPageSize = 1020
    static let headerSize = 48
    static let sectionHeaderSize = 32
    static let recordsPerPacket = 2048
    static let libraryVersion = "Scanvas E57 writer 1.0"

    private let handle: FileHandle
    private let fileGUID: String
    private let scanGUID: String
    private let name: String
    private var page: [UInt8] = []
    private var logical: Int = 0
    private var page0: [UInt8]?
    private var pending: [UInt8] = []          // whole pages not yet handed to the file
    private var physicalLength: Int = 0        // bytes handed to `pending` / the file so far
    private(set) var count = 0
    private var lo: [Double]?
    private var hi: [Double] = [0, 0, 0]
    private var xs: [Double] = []
    private var ys: [Double] = []
    private var zs: [Double] = []
    private var rs: [UInt8] = []
    private var gs: [UInt8] = []
    private var bs: [UInt8] = []
    private var closed = false

    /// A new braced GUID string for `fileGUID` / `scanGUID`.
    static func newGUID() -> String { "{" + UUID().uuidString + "}" }

    init(url: URL, fileGUID: String, scanGUID: String, name: String) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        handle = try FileHandle(forWritingTo: url)
        self.fileGUID = fileGUID
        self.scanGUID = scanGUID
        self.name = name
        page.reserveCapacity(Self.logicalPageSize)
        xs.reserveCapacity(Self.recordsPerPacket)
        ys.reserveCapacity(Self.recordsPerPacket)
        zs.reserveCapacity(Self.recordsPerPacket)
        // Placeholders: file header and section header, patched in finish().
        try write([UInt8](repeating: 0, count: Self.headerSize))
        try write([UInt8](repeating: 0, count: Self.sectionHeaderSize))
    }

    deinit {
        if !closed { try? handle.close() }
    }

    // MARK: CRC-32C (Castagnoli, reflected 0x82F63B78)

    static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for n in 0..<256 {
            var c = UInt32(n)
            for _ in 0..<8 {
                if c & 1 != 0 {
                    c = (c >> 1) ^ 0x82F6_3B78
                } else {
                    c >>= 1
                }
            }
            table[n] = c
        }
        return table
    }()

    static func crc32c(_ data: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        crcTable.withUnsafeBufferPointer { t in
            for b in data {
                let i = Int((crc ^ UInt32(b)) & 0xFF)
                crc = t[i] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    static func physicalOffset(_ logical: Int) -> Int {
        (logical / logicalPageSize) * pageSize + logical % logicalPageSize
    }

    // MARK: Bounds text

    /// Double metres → integer micrometres, rounded down (minimum) or up (maximum). Non-finite → 0; clamped to
    /// ±1e12 m. Same steps as to_micrometres in the reference, so the text is identical.
    static func micrometres(_ v: Double, roundUp: Bool) -> Int64 {
        if !v.isFinite { return 0 }
        var s = v * 1_000_000.0
        let limit = 1.0e18
        if s > limit { s = limit }
        if s < -limit { s = -limit }
        var i = Int64(s)           // truncates toward zero, like int() in Python
        if roundUp {
            if Double(i) < s { i += 1 }
        } else {
            if Double(i) > s { i -= 1 }
        }
        return i
    }

    /// Integer micrometres → decimal metres with exactly 6 decimals, e.g. -1500 → "-0.001500".
    static func formatMicrometres(_ um: Int64) -> String {
        let neg = um < 0
        let a = neg ? -um : um
        let whole = a / 1_000_000
        let frac = a % 1_000_000
        var fracText = String(frac)
        while fracText.count < 6 { fracText = "0" + fracText }
        var text = String(whole) + "." + fracText
        if neg { text = "-" + text }
        return text
    }

    static func cdata(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>", options: .literal)
        return "<![CDATA[" + escaped + "]]>"
    }

    // MARK: XML

    static func makeXML(fileGUID: String, scanGUID: String, name: String, count: Int, sectionPhysical: Int,
                        lo: [Double]?, hi: [Double]) -> [UInt8] {
        func b(_ v: Double, _ up: Bool) -> String {
            if lo == nil { return "0.000000" }
            return formatMicrometres(micrometres(v, roundUp: up))
        }
        var x = ""
        x += "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        x += "<e57Root type=\"Structure\" xmlns=\"http://www.astm.org/COMMIT/E57/2010-e57-v1.0\">\n"
        x += "<formatName type=\"String\">" + cdata("ASTM E57 3D Imaging Data File") + "</formatName>\n"
        x += "<guid type=\"String\">" + cdata(fileGUID) + "</guid>\n"
        x += "<versionMajor type=\"Integer\">1</versionMajor>\n"
        x += "<versionMinor type=\"Integer\">0</versionMinor>\n"
        x += "<e57LibraryVersion type=\"String\">" + cdata(libraryVersion) + "</e57LibraryVersion>\n"
        x += "<coordinateMetadata type=\"String\"></coordinateMetadata>\n"
        x += "<data3D type=\"Vector\" allowHeterogeneousChildren=\"1\">\n"
        x += "<vectorChild type=\"Structure\">\n"
        x += "<guid type=\"String\">" + cdata(scanGUID) + "</guid>\n"
        x += "<name type=\"String\">" + cdata(name) + "</name>\n"
        x += "<description type=\"String\">" + cdata("Exported by Scanvas. Metres, Z up, floor at 0.") + "</description>\n"
        x += "<cartesianBounds type=\"Structure\">\n"
        let axes = ["x", "y", "z"]
        for k in 0..<3 {
            let mn = b(lo?[k] ?? 0, false)
            let mx = b(lo == nil ? 0 : hi[k], true)
            x += "<" + axes[k] + "Minimum type=\"Float\">" + mn + "</" + axes[k] + "Minimum>\n"
            x += "<" + axes[k] + "Maximum type=\"Float\">" + mx + "</" + axes[k] + "Maximum>\n"
        }
        x += "</cartesianBounds>\n"
        x += "<colorLimits type=\"Structure\">\n"
        for c in ["Red", "Green", "Blue"] {
            x += "<color" + c + "Minimum type=\"Integer\">0</color" + c + "Minimum>\n"
            x += "<color" + c + "Maximum type=\"Integer\">255</color" + c + "Maximum>\n"
        }
        x += "</colorLimits>\n"
        x += "<points type=\"CompressedVector\" fileOffset=\"" + String(sectionPhysical)
        x += "\" recordCount=\"" + String(count) + "\">\n"
        x += "<prototype type=\"Structure\">\n"
        for a in ["X", "Y", "Z"] {
            x += "<cartesian" + a + " type=\"Float\" precision=\"double\"/>\n"
        }
        for c in ["Red", "Green", "Blue"] {
            x += "<color" + c + " type=\"Integer\" minimum=\"0\" maximum=\"255\"/>\n"
        }
        x += "</prototype>\n"
        x += "<codecs type=\"Vector\" allowHeterogeneousChildren=\"1\">\n"
        x += "</codecs>\n"
        x += "</points>\n"
        x += "</vectorChild>\n"
        x += "</data3D>\n"
        x += "<images2D type=\"Vector\" allowHeterogeneousChildren=\"1\">\n"
        x += "</images2D>\n"
        x += "</e57Root>\n"
        var data = [UInt8](x.utf8)
        while data.count % 4 != 0 { data.append(0x20) }
        return data
    }

    // MARK: Paged output

    /// Writes logical bytes; inserts a CRC after every 1020.
    private func write(_ data: [UInt8]) throws {
        var i = 0
        let n = data.count
        while i < n {
            let room = Self.logicalPageSize - page.count
            let take = min(room, n - i)
            page.append(contentsOf: data[i..<(i + take)])
            i += take
            logical += take
            if page.count == Self.logicalPageSize {
                try flushPage()
            }
        }
    }

    private func flushPage() throws {
        if page0 == nil { page0 = page }
        let crc = Self.crc32c(page)
        pending.append(contentsOf: page)
        pending.append(UInt8((crc >> 24) & 0xFF))
        pending.append(UInt8((crc >> 16) & 0xFF))
        pending.append(UInt8((crc >> 8) & 0xFF))
        pending.append(UInt8(crc & 0xFF))
        physicalLength += Self.pageSize
        page.removeAll(keepingCapacity: true)
        if pending.count >= 1 << 20 { try flushPending() }
    }

    private func flushPending() throws {
        guard !pending.isEmpty else { return }
        try handle.write(contentsOf: Data(pending))
        pending.removeAll(keepingCapacity: true)
    }

    // MARK: Points

    func append(_ p: SIMD3<Float>, _ c: SIMD3<UInt8>) throws {
        let x = Double(p.x)
        let y = Double(p.y)
        let z = Double(p.z)
        if var l = lo {
            let v: [Double] = [x, y, z]
            for k in 0..<3 {
                if v[k] < l[k] { l[k] = v[k] }
                if v[k] > hi[k] { hi[k] = v[k] }
            }
            lo = l
        } else {
            lo = [x, y, z]
            hi = [x, y, z]
        }
        xs.append(x)
        ys.append(y)
        zs.append(z)
        rs.append(c.x)
        gs.append(c.y)
        bs.append(c.z)
        count += 1
        if xs.count == Self.recordsPerPacket {
            try packet()
        }
    }

    private static func littleEndian(_ values: [Double]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(values.count * 8)
        for v in values {
            let bits = v.bitPattern
            for k in 0..<8 { out.append(UInt8((bits >> (8 * UInt64(k))) & 0xFF)) }
        }
        return out
    }

    private static func put16(_ v: Int, _ out: inout [UInt8]) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
    }

    private static func put64(_ v: Int, _ out: inout [UInt8]) {
        let u = UInt64(v)
        for k in 0..<8 { out.append(UInt8((u >> (8 * UInt64(k))) & 0xFF)) }
    }

    private func packet() throws {
        let n = xs.count
        if n == 0 { return }
        let streams: [[UInt8]] = [
            Self.littleEndian(xs),
            Self.littleEndian(ys),
            Self.littleEndian(zs),
            rs,
            gs,
            bs,
        ]
        var length = 6 + 2 * streams.count
        for s in streams { length += s.count }
        let padding = (4 - length % 4) % 4
        length += padding
        var head: [UInt8] = [1, 0]
        Self.put16(length - 1, &head)
        Self.put16(streams.count, &head)
        for s in streams { Self.put16(s.count, &head) }
        try write(head)
        for s in streams { try write(s) }
        try write([UInt8](repeating: 0, count: padding))
        xs.removeAll(keepingCapacity: true)
        ys.removeAll(keepingCapacity: true)
        zs.removeAll(keepingCapacity: true)
        rs.removeAll(keepingCapacity: true)
        gs.removeAll(keepingCapacity: true)
        bs.removeAll(keepingCapacity: true)
    }

    /// Writes the last packet, the XML and the headers, and closes the file.
    func finish() throws {
        try packet()
        let sectionLogical = Self.headerSize
        let sectionLength = logical - sectionLogical
        let xmlLogical = logical
        let xml = Self.makeXML(fileGUID: fileGUID, scanGUID: scanGUID, name: name, count: count,
                               sectionPhysical: Self.physicalOffset(sectionLogical), lo: lo, hi: hi)
        try write(xml)
        // Pad the last page with zeros.
        if !page.isEmpty {
            try write([UInt8](repeating: 0, count: Self.logicalPageSize - page.count))
        }
        try flushPending()
        let fileLength = physicalLength
        let dataPhysical = Self.physicalOffset(sectionLogical + Self.sectionHeaderSize)
        var header = [UInt8]("ASTM-E57".utf8)
        header += [1, 0, 0, 0, 0, 0, 0, 0]                 // major 1, minor 0 (uint32 each)
        Self.put64(fileLength, &header)
        Self.put64(Self.physicalOffset(xmlLogical), &header)
        Self.put64(xml.count, &header)
        Self.put64(Self.pageSize, &header)
        header += [1, 0, 0, 0, 0, 0, 0, 0]                 // section id 1, 7 reserved bytes
        Self.put64(sectionLength, &header)
        Self.put64(dataPhysical, &header)
        Self.put64(0, &header)                             // no index packets
        guard var first = page0 else { throw CocoaError(.fileWriteUnknown) }
        first.replaceSubrange(0..<header.count, with: header)
        let crc = Self.crc32c(first)
        first.append(UInt8((crc >> 24) & 0xFF))
        first.append(UInt8((crc >> 16) & 0xFF))
        first.append(UInt8((crc >> 8) & 0xFF))
        first.append(UInt8(crc & 0xFF))
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(first))
        closed = true
        try handle.close()
    }
}
