import Foundation

// E57 writer test (plan D3). Writes the same test clouds as Tests/E57/e57_reference.py and checks that every file
// is byte-for-byte what the reference writes: FNV-1a 64 hash and length. The reference's files were read back by
// independent E57 readers (Tests/E57/verify.py: pye57 0.4.19 / libE57Format, e57 0.3.0 / Rust e57 0.11.13,
// pymeshlab 2025.7.post1 / libE57Format 3.1.1), so equal bytes mean the Swift writer's files read the same way.
// Expected values: `python3 Tests/E57/e57_reference.py hashes <folder>`.
// Build: swiftc -O App/Sources/Export/E57Writer.swift Tests/E57/main.swift -o e57-test && ./e57-test

var failures = 0
func check(_ ok: Bool, _ what: String) {
    if !ok {
        failures += 1
        print("FAIL: \(what)")
    }
}

let fileGUID = "{6A3B1F2E-0C4D-4E5F-8A9B-1C2D3E4F5A6B}"
let scanGUID = "{0F1E2D3C-4B5A-4968-8776-A5B4C3D2E1F0}"

/// xorshift64*: the same integer sequence as Rng in the reference.
struct Rng {
    var s: UInt64
    mutating func next() -> UInt64 {
        var x = s
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        s = x
        return x &* 0x2545_F491_4F6C_DD1D
    }
}

struct Case {
    var name: String
    var count: Int
    var seed: UInt64
    var shift: Int
    var scene: String
    var hash: UInt64
    var length: Int
}

let cases: [Case] = [
    Case(name: "empty", count: 0, seed: 1, shift: -10, scene: "Empty", hash: 0xF3E2_6725_1AB5_8396, length: 3072),
    Case(name: "one", count: 1, seed: 2, shift: -10, scene: "One point", hash: 0x5D5E_B05A_8EE6_2AE9, length: 3072),
    Case(name: "thousand", count: 1000, seed: 3, shift: -10, scene: "Scan", hash: 0x3237_7134_B40A_096C, length: 29696),
    Case(name: "large", count: 1000, seed: 4, shift: 0,
         scene: "Big ]]> name, \u{e9}\u{e8} \u{627}\u{644}\u{645}\u{633}\u{62D}",
         hash: 0x927F_0E2C_6B87_B4C2, length: 29696),
    Case(name: "hundredk", count: 100_000, seed: 5, shift: -12, scene: "Scan", hash: 0x6A88_678E_C9E0_326B, length: 2_714_624),
    Case(name: "million", count: 1_000_000, seed: 6, shift: -10, scene: "Scan", hash: 0x32E6_7335_7452_EFF6, length: 27_118_592),
]

func fnv1a64(_ data: Data) -> UInt64 {
    var h: UInt64 = 0xCBF2_9CE4_8422_2325
    data.withUnsafeBytes { raw in
        for b in raw {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01B3
        }
    }
    return h
}

func hex(_ v: UInt64) -> String {
    let s = String(v, radix: 16, uppercase: true)
    return "0x" + String(repeating: "0", count: max(0, 16 - s.count)) + s
}

// Pieces first, so a failure says where.
check(E57Writer.crc32c(Array("123456789".utf8)) == 0xE306_9283, "CRC-32C check value")
check(E57Writer.physicalOffset(0) == 0, "physical 0")
check(E57Writer.physicalOffset(1019) == 1019, "physical 1019")
check(E57Writer.physicalOffset(1020) == 1024, "physical 1020")
check(E57Writer.physicalOffset(2041) == 2049, "physical 2041")
check(E57Writer.formatMicrometres(0) == "0.000000", "format 0")
check(E57Writer.formatMicrometres(-1500) == "-0.001500", "format -1500")
check(E57Writer.formatMicrometres(12_345_678) == "12.345678", "format 12345678")
check(E57Writer.micrometres(0.0015, roundUp: false) == 1500 || E57Writer.micrometres(0.0015, roundUp: false) == 1499,
      "micrometres down")
check(E57Writer.micrometres(-0.25, roundUp: false) == -250_000, "micrometres exact negative")
check(E57Writer.micrometres(1e-7, roundUp: true) == 1, "micrometres up")
check(E57Writer.micrometres(-1e-7, roundUp: false) == -1, "micrometres down negative")
check(E57Writer.micrometres(.nan, roundUp: true) == 0, "micrometres NaN")
check(E57Writer.cdata("a]]>b") == "<![CDATA[a]]]]><![CDATA[>b]]>", "CDATA escape")

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("e57-test-\(getpid())", isDirectory: true)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }

for c in cases {
    let url = dir.appendingPathComponent(c.name + ".e57")
    let start = Date()
    do {
        let w = try E57Writer(url: url, fileGUID: fileGUID, scanGUID: scanGUID, name: c.scene)
        var rng = Rng(s: c.seed)
        let scale = Float(sign: .plus, exponent: c.shift, significand: 1)
        for _ in 0..<c.count {
            var v: [Float] = []
            for _ in 0..<3 {
                let k = Int64((rng.next() >> 40) & 0xFF_FFFF)
                let f = Float(k - 0x80_0000)
                v.append(f * scale)
            }
            let r = rng.next()
            let p = SIMD3<Float>(v[0], v[1], v[2])
            let col = SIMD3<UInt8>(UInt8((r >> 8) & 0xFF), UInt8((r >> 16) & 0xFF), UInt8((r >> 24) & 0xFF))
            try w.append(p, col)
        }
        try w.finish()
        check(w.count == c.count, "\(c.name): count")
        let data = try Data(contentsOf: url)
        let h = fnv1a64(data)
        let seconds = Date().timeIntervalSince(start)
        print("(\"\(c.name)\", \(hex(h)), \(data.count)),  \(String(format: "%.2f", seconds)) s")
        check(data.count == c.length, "\(c.name): length \(data.count), reference \(c.length)")
        check(h == c.hash, "\(c.name): FNV-1a \(hex(h)), reference \(hex(c.hash))")
    } catch {
        check(false, "\(c.name): \(error)")
    }
}

if failures > 0 {
    print("\(failures) E57 check(s) failed")
    exit(1)
}
print("E57 writer matches the verified reference byte for byte.")
