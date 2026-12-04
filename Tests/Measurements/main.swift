// Checks the measurements.json model (App/Sources/Models/SavedMeasurement.swift). Built and run by CI:
//   swiftc -O App/Sources/Models/SavedMeasurement.swift Tests/Measurements/main.swift -o measure-test && ./measure-test

import Foundation
import simd

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

// Round trip.
let d = SavedMeasurement(a: SIMD3<Float>(0, 0, 0), b: SIMD3<Float>(3, 4, 0), label: "Door", kind: .distance)
let h = SavedMeasurement(a: SIMD3<Float>(1, -0.25, 2), b: SIMD3<Float>(1, 2.45, 2), kind: .height)
let data = try! SavedMeasurementFile.encode([d, h])
let back = SavedMeasurementFile.decode(data)
check(back == [d, h], "encode then decode gives the same list")
check(abs(back[0].length - 5) < 1e-6, "distance length is 5")
check(abs(back[1].length - 2.7) < 1e-5, "height length is 2.7")
check(back[1].label == nil, "missing label stays nil")
check(back[0].title(number: 1) == "Door", "title uses the label")
check(back[1].title(number: 2) == "Height 2", "title without label is kind + number")

// The written JSON has the agreed field names and point arrays.
let object = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
check(object?.count == 2, "file is a JSON array of two objects")
if let first = object?.first {
    check(first["kind"] as? String == "distance", "kind is written as text")
    check((first["a"] as? [Double])?.count == 3, "a is written as [x, y, z]")
    check(first["label"] as? String == "Door", "label is written")
    check(first["id"] is String, "id is written as text")
}
if let second = object?.last {
    check(second["label"] == nil, "no label key when there is no label")
}

// Tolerance: missing optional fields, unknown kind, bad entries, not an array.
let loose = """
[
  {"a": [0, 0, 0], "b": [0, 2, 0]},
  {"id": "6B1C6E1E-6A2B-4C8E-9C51-0B1D2C3E4F50", "a": [1, 1, 1], "b": [2, 1, 1], "kind": "volume", "label": "x"},
  {"a": [0, 0], "b": [1, 1, 1]},
  {"b": [1, 1, 1]},
  42,
  {"a": [0, 0, 0], "b": [0, 0, 1], "kind": "height", "extra": true}
]
"""
let tolerant = SavedMeasurementFile.decode(Data(loose.utf8))
check(tolerant.count == 3, "bad entries are skipped, good ones kept (got \(tolerant.count))")
if tolerant.count == 3 {
    check(tolerant[0].kind == .distance, "missing kind counts as a distance")
    check(abs(tolerant[0].length - 2) < 1e-6, "length from points")
    check(tolerant[1].kind == .distance, "unknown kind counts as a distance")
    check(tolerant[1].id.uuidString == "6B1C6E1E-6A2B-4C8E-9C51-0B1D2C3E4F50", "id is read")
    check(tolerant[0].id != tolerant[2].id, "missing ids get distinct new ids")
    check(tolerant[2].kind == .height, "height kind is read; unknown keys ignored")
}
check(SavedMeasurementFile.decode(Data("{}".utf8)).isEmpty, "an object instead of an array gives an empty list")
check(SavedMeasurementFile.decode(Data("not json".utf8)).isEmpty, "garbage gives an empty list")

// Files: missing file → empty; save then load.
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("measure-test-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let url = dir.appendingPathComponent("measurements.json")
check(SavedMeasurementFile.load(url).isEmpty, "missing file gives an empty list")
try! SavedMeasurementFile.save([d, h], to: url)
check(SavedMeasurementFile.load(url) == [d, h], "save then load gives the same list")
try? FileManager.default.removeItem(at: dir)

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All measurement checks passed")
