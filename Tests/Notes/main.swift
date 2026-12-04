// Checks the notes.json model (App/Sources/Models/PinnedNote.swift). Built and run by CI:
//   swiftc -O App/Sources/Models/PinnedNote.swift Tests/Notes/main.swift -o notes-test && ./notes-test

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

// Round trip, with a whole-second date (what the app writes).
let when = Date(timeIntervalSince1970: 1_796_000_000)
let a = PinnedNote(position: SIMD3<Float>(1, 0.5, -2), normal: SIMD3<Float>(0, 0, 1), title: "Crack",
                   text: "Hairline crack above the door.\nAbout 40 cm long.", severity: .major,
                   photo: PinnedNote.photoFileName(for: UUID()), date: when)
let b = PinnedNote(position: SIMD3<Float>(0, 0, 0), date: when)
let data = try! PinnedNoteFile.encode([a, b])
let back = PinnedNoteFile.decode(data)
check(back == [a, b], "encode then decode gives the same list")
check(back.first?.severity == .major, "severity survives")
check(back.last?.photo == nil, "no photo stays nil")
check(back.last?.displayTitle(number: 2) == "Note 2", "empty title shows as Note + number")
check(back.first?.displayTitle(number: 1) == "Crack", "title is shown when present")

// The written JSON has the agreed field names and shapes.
let object = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
check(object?.count == 2, "file is a JSON array of two objects")
if let first = object?.first {
    check((first["position"] as? [Double])?.count == 3, "position is written as [x, y, z]")
    check((first["normal"] as? [Double])?.count == 3, "normal is written as [x, y, z]")
    check(first["severity"] as? String == "major", "severity is written as text")
    check(first["id"] is String, "id is written as text")
    let dateText = first["date"] as? String ?? ""
    check(dateText == "2026-11-30T00:53:20Z", "date is ISO 8601 (got \(dateText))")
    check((first["photo"] as? String)?.hasSuffix(".jpg") == true, "photo is a file name")
}
if let second = object?.last {
    check(second["photo"] == nil, "no photo key when there is no photo")
}

// Tolerance: missing optional fields, unknown severity, unsafe photo names, bad entries, not an array.
let loose = """
[
  {"position": [0, 1, 0]},
  {"id": "6B1C6E1E-6A2B-4C8E-9C51-0B1D2C3E4F50", "position": [1, 1, 1], "normal": [0, 1], "severity": "critical",
   "title": "Damp", "photo": "../../secret.jpg", "date": "2026-12-01T10:00:00.250Z"},
  {"position": [0, 0]},
  {"normal": [0, 0, 1]},
  "text",
  {"position": [2, 0, 1], "severity": "minor", "photo": "A.jpg", "date": "not a date", "extra": true}
]
"""
let tolerant = PinnedNoteFile.decode(Data(loose.utf8))
check(tolerant.count == 3, "bad entries are skipped, good ones kept (got \(tolerant.count))")
if tolerant.count == 3 {
    check(tolerant[0].severity == .info && tolerant[0].title.isEmpty && tolerant[0].text.isEmpty,
          "missing fields get defaults")
    check(tolerant[0].normal == .zero, "missing normal is zero")
    check(tolerant[1].severity == .info, "unknown severity reads as info")
    check(tolerant[1].normal == .zero, "a normal without three numbers is zero")
    check(tolerant[1].photo == nil, "a photo path with folders is dropped")
    check(tolerant[1].id.uuidString == "6B1C6E1E-6A2B-4C8E-9C51-0B1D2C3E4F50", "id is kept")
    let expected = Date(timeIntervalSince1970: 1_796_119_200.25)
    check(abs(tolerant[1].date.timeIntervalSince(expected)) < 0.01, "fractional-second dates are read")
    check(tolerant[2].severity == .minor && tolerant[2].photo == "A.jpg", "minor severity and a plain photo name")
    check(abs(tolerant[2].date.timeIntervalSinceNow) < 120, "an unreadable date becomes now")
}
check(PinnedNoteFile.decode(Data("{}".utf8)).isEmpty, "an object instead of an array gives an empty list")
check(PinnedNoteFile.decode(Data("garbage".utf8)).isEmpty, "garbage gives an empty list")
check(PinnedNoteFile.load(URL(fileURLWithPath: "/nonexistent/notes.json")).isEmpty, "a missing file gives an empty list")

// File names.
check(PinnedNote.isPlainFileName("x.jpg"), "plain name accepted")
check(!PinnedNote.isPlainFileName("Notes/x.jpg") && !PinnedNote.isPlainFileName("..") && !PinnedNote.isPlainFileName(""),
      "names with folders, .. or empty are refused")
let id = UUID()
check(PinnedNote.photoFileName(for: id) == id.uuidString + ".jpg", "photo file is <id>.jpg")

// Save and load through a real file.
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("notes-test-\(UUID().uuidString).json")
do {
    try PinnedNoteFile.save([a], to: tmp)
    check(PinnedNoteFile.load(tmp) == [a], "save then load gives the same list")
} catch {
    check(false, "saving failed: \(error)")
}
try? FileManager.default.removeItem(at: tmp)

// now() is whole seconds, so a new note reads back unchanged.
let fresh = PinnedNote(position: SIMD3<Float>(0.1, 0.2, 0.3))
check(PinnedNoteFile.decode(try! PinnedNoteFile.encode([fresh])) == [fresh], "a new note reads back unchanged")

// Severity colours are distinct.
check(Set(NoteSeverity.allCases.map { "\($0.rgb)" }).count == 3, "three different severity colours")

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All notes checks passed")
