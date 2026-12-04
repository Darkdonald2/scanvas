// Checks resumable Space processing (plan E2): processing.json, the decision which step to run next, and the
// keyframe and camera files. Built and run by CI on a Mac:
//   swiftc -O App/Sources/Process/ProcessingState.swift Tests/ProcessingState/main.swift -o processing-state-test && ./processing-state-test
//
// 1. The state file round-trips; reaching a stage adds its lines and resets the attempt count; the auto-resume limit.
// 2. Unknown or missing versions, damaged JSON and unknown stages give "cannot resume" with a message, never a crash.
// 3. The next step for every stage, with refinement or colour off, and going back when an earlier output is missing.
// 4. Missing inputs (saved scan, keyframes, photos) give "cannot resume"; no state file gives "nothing".
// 5. Step order helpers. 6. The folder check and the whole decision on a real temporary folder.
// 7. The keyframe file: exact round trip (bit patterns), photos-only reading, no file until finished, a cut-off or
//    damaged file is refused, wrong sizes and counts are refused. 8. The camera file round trip and damage.

import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

let full = ProcessingSettings(clean: false, refine: true, smooth: true, colour: true, fillHoles: true,
                              compact: true, fullRes: true, photoFrames: 12)
var noRefine = full
noRefine.refine = false
var noColour = full
noColour.colour = false
var noPhotos = full
noPhotos.photoFrames = 0
let notes = ProcessingNotes(coverage: "coverage: 10 keyframe photos added, 99 cells", overlay: nil,
                            startHold: "start hold: 3 camera frames held back", warnings: "capture warnings: 2 photos skipped")

func state(_ stage: ProcessingStage, _ s: ProcessingSettings = full) -> ProcessingState {
    var st = ProcessingState(stage: stage, settings: s, notes: notes)
    // Whole seconds, so the dates compare equal after a trip through JSON.
    st.started = Date(timeIntervalSinceReferenceDate: 786_000_000)
    st.updated = Date(timeIntervalSinceReferenceDate: 786_000_100)
    return st
}

let everything = ProcessingDisk(collected: true, keyframes: true, mesh: true, cameras: true, photos: true)

// MARK: 1. State file

print("State file")
do {
    var s = state(.inputsSaved)
    s.log = ["collected: 10 triangles"]
    s.attempts = 2
    let data = try JSONEncoder().encode(s)
    let back = ProcessingResume.decode(data)
    check(back.state == s && back.message == nil, "processing.json round-trips")
    let object = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    check(object["version"] as? Int == ProcessingState.currentVersion, "the version is written")
    check(object["stage"] as? String == "inputs-saved", "the stage is written as text")

    var r = s
    r.reached(.meshSaved, lines: ["smoothed: 8 triangles"])
    check(r.stage == ProcessingStage.meshSaved.rawValue, "reaching a stage records it")
    check(r.log == ["collected: 10 triangles", "smoothed: 8 triangles"], "reaching a stage adds its lines")
    check(r.attempts == 0, "reaching a stage resets the attempt count")
    var tries = state(.meshSaved)
    for _ in 0..<(ProcessingState.autoResumeLimit - 1) { tries.attempts += 1 }
    check(tries.mayAutoResume, "below the limit processing continues by itself")
    tries.attempts += 1
    check(!tries.mayAutoResume, "after \(ProcessingState.autoResumeLimit) starts at one stage it no longer continues by itself")
} catch {
    check(false, "state file encodes: \(error)")
}

// MARK: 2. Versions and damage

print("Versions and damage")
do {
    var json = (try JSONSerialization.jsonObject(with: try JSONEncoder().encode(state(.meshSaved)))) as? [String: Any] ?? [:]
    json["version"] = ProcessingState.currentVersion + 1
    let newer = try JSONSerialization.data(withJSONObject: json)
    check(ProcessingResume.plan(stateData: newer, disk: everything) == .cannotResume(ProcessingResume.versionMessage),
          "a newer version cannot be resumed (version message)")
    json["version"] = 0
    let older = try JSONSerialization.data(withJSONObject: json)
    check(ProcessingResume.plan(stateData: older, disk: everything) == .cannotResume(ProcessingResume.versionMessage),
          "an older version cannot be resumed")
    json.removeValue(forKey: "version")
    let none = try JSONSerialization.data(withJSONObject: json)
    check(ProcessingResume.plan(stateData: none, disk: everything) == .cannotResume(ProcessingResume.versionMessage),
          "a file without a version cannot be resumed")
    json["version"] = ProcessingState.currentVersion
    json["stage"] = "polished"
    let unknownStage = try JSONSerialization.data(withJSONObject: json)
    check(ProcessingResume.plan(stateData: unknownStage, disk: everything) == .cannotResume(ProcessingResume.stageMessage),
          "an unknown stage cannot be resumed")
    json["stage"] = "mesh-saved"
    json.removeValue(forKey: "settings")
    let noSettings = try JSONSerialization.data(withJSONObject: json)
    check(ProcessingResume.plan(stateData: noSettings, disk: everything) == .cannotResume(ProcessingResume.damagedMessage),
          "a file missing its settings is reported damaged")
    check(ProcessingResume.plan(stateData: Data("{not json".utf8), disk: everything) == .cannotResume(ProcessingResume.damagedMessage),
          "broken JSON is reported damaged")
    check(ProcessingResume.plan(stateData: Data(), disk: everything) == .cannotResume(ProcessingResume.damagedMessage),
          "an empty file is reported damaged")
    check(ProcessingResume.plan(stateData: nil, disk: everything) == .nothing, "no state file: nothing to show (old or finished scan)")
} catch {
    check(false, "version tests ran: \(error)")
}

// MARK: 3. Next step

print("Next step")
func plan(_ s: ProcessingState, _ d: ProcessingDisk) -> ProcessingPlan { ProcessingResume.plan(state: s, disk: d) }
let inputsOnly = ProcessingDisk(collected: true, keyframes: true, mesh: false, cameras: false, photos: true)
check(plan(state(.inputsSaved), inputsOnly) == .run(.mesh), "inputs saved: run the mesh step")
check(plan(state(.meshSaved), everything) == .run(.refine), "mesh saved: refine cameras")
check(plan(state(.camerasRefined), everything) == .run(.texture), "cameras refined: texture")
check(plan(state(.textured), everything) == .run(.finish), "textured: finish")
check(plan(state(.meshSaved, noRefine), everything) == .run(.texture), "mesh saved, refinement off: texture")
check(plan(state(.meshSaved, noColour), everything) == .run(.finish), "mesh saved, colour off: finish")
check(plan(state(.inputsSaved, noColour), inputsOnly) == .run(.mesh), "inputs saved, colour off: mesh step")
// A half-written step leaves the previous stage: the decision goes back to the step that makes what is missing.
var noMesh = everything
noMesh.mesh = false
check(plan(state(.meshSaved), noMesh) == .run(.mesh), "mesh.bin missing at 'mesh saved': run the mesh step again")
check(plan(state(.textured), noMesh) == .run(.mesh), "mesh.bin missing at 'textured': back to the mesh step")
var noCameras = everything
noCameras.cameras = false
check(plan(state(.camerasRefined), noCameras) == .run(.refine), "cameras.bin missing: refine again")
check(plan(state(.camerasRefined, noRefine), noCameras) == .run(.texture), "refinement off: cameras.bin not needed")
var finishOnly = ProcessingDisk()
finishOnly.mesh = true
check(plan(state(.textured), finishOnly) == .run(.finish), "finishing needs only mesh.bin (photos may already be deleted)")

// MARK: 4. Missing inputs

print("Missing inputs")
var noCollected = inputsOnly
noCollected.collected = false
check(plan(state(.inputsSaved), noCollected) == .cannotResume(ProcessingResume.inputsMessage), "saved mesh missing: cannot resume")
var noKeyframes = everything
noKeyframes.keyframes = false
check(plan(state(.meshSaved), noKeyframes) == .cannotResume(ProcessingResume.inputsMessage), "keyframes missing: cannot resume")
check(plan(state(.camerasRefined), noKeyframes) == .cannotResume(ProcessingResume.inputsMessage), "keyframes missing before texturing: cannot resume")
check(plan(state(.meshSaved, noColour), noKeyframes) == .run(.finish), "colour off: keyframes not needed to finish")
var noPhotoDir = everything
noPhotoDir.photos = false
check(plan(state(.camerasRefined), noPhotoDir) == .cannotResume(ProcessingResume.photosMessage), "photos missing: cannot resume")
check(plan(state(.camerasRefined, noPhotos), noPhotoDir) == .run(.texture), "no photos were taken: the photo folder is not needed")
var nothingAtAll = ProcessingDisk()
nothingAtAll.photos = true
check(plan(state(.textured), nothingAtAll) == .cannotResume(ProcessingResume.inputsMessage), "nothing left on disk: cannot resume")
check(!ProcessingPlan.cannotResume("x").canRun && ProcessingPlan.run(.mesh).canRun && !ProcessingPlan.nothing.canRun, "canRun")

// MARK: 5. Steps

print("Steps")
check(ProcessingStep.mesh.next(full) == .refine && ProcessingStep.refine.next(full) == .texture, "next with everything on")
check(ProcessingStep.mesh.next(noRefine) == .texture, "next skips refinement when off")
check(ProcessingStep.mesh.next(noColour) == .finish, "next skips refinement and texturing without colour")
check(ProcessingStep.finish.next(full) == nil, "nothing after finish")
check(ProcessingStep.finish.previous(noRefine) == .texture && ProcessingStep.texture.previous(noRefine) == .mesh, "previous skips refinement when off")
check(ProcessingStep.mesh.previous(full) == nil, "nothing before the mesh step")
check(ProcessingStep.refine.firstApplicable(noColour) == .finish, "first applicable step")
check(ProcessingStep.mesh.reaches == .meshSaved && ProcessingStep.texture.reaches == .textured && ProcessingStep.finish.reaches == nil, "stages reached")
check(ProcessingStage.allCases.map { $0.nextStep } == [.mesh, .refine, .texture, .finish], "next step of each stage")

// MARK: 6. On disk

print("Project folder")
let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("scanvas-e2-test-\(UUID().uuidString)", isDirectory: true)
let project = root.appendingPathComponent("project", isDirectory: true)
do {
    let work = ProcessingStateFile.workFolder(in: project)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    check(ProcessingStateFile.plan(in: project) == .nothing, "a folder without processing.json: nothing")
    check(!ProcessingStateFile.exists(in: project), "no state file yet")
    try ProcessingStateFile.save(state(.inputsSaved), in: project)
    check(ProcessingStateFile.load(in: project) == state(.inputsSaved), "the state file is saved and read back")
    check(ProcessingStateFile.plan(in: project) == .cannotResume(ProcessingResume.inputsMessage), "no saved inputs yet: cannot resume")
    try Data([1]).write(to: work.appendingPathComponent(ProcessingFile.collected))
    try Data([1]).write(to: work.appendingPathComponent(ProcessingFile.keyframes))
    try fm.createDirectory(at: project.appendingPathComponent("Keyframes"), withIntermediateDirectories: true)
    let disk = ProcessingDisk(folder: project)
    check(disk == ProcessingDisk(collected: true, keyframes: true, mesh: false, cameras: false, photos: true), "the folder check sees what is there")
    check(ProcessingStateFile.plan(in: project) == .run(.mesh), "inputs saved on disk: run the mesh step")
    try ProcessingStateFile.save(state(.meshSaved), in: project)
    check(ProcessingStateFile.plan(in: project) == .run(.mesh), "'mesh saved' without mesh.bin (cut off mid-write): mesh step again")
    try Data([1]).write(to: project.appendingPathComponent("mesh.bin"))
    check(ProcessingStateFile.plan(in: project) == .run(.refine), "with mesh.bin: refine")
    try Data("garbage".utf8).write(to: ProcessingStateFile.url(in: project))
    check(ProcessingStateFile.plan(in: project) == .cannotResume(ProcessingResume.damagedMessage), "a damaged state file on disk: cannot resume")
    check(ProcessingStateFile.load(in: project) == nil, "a damaged state file loads as nil")
} catch {
    check(false, "folder tests ran: \(error)")
}

// MARK: 7. Keyframe file

print("Keyframe file")
let w = 8, h = 6
func record(_ n: Int, photo: Int32, depth: Bool, rgb: Bool) -> KeyframeRecord {
    var pose: [Float] = []
    for i in 0..<16 { pose.append(Float(i) * 0.1 + Float(n)) }
    pose[3] = -0.0                                  // signed zero must survive
    pose[7] = Float.leastNonzeroMagnitude           // and denormals
    let colours: [UInt8] = rgb ? (0..<(w * h * 3)).map { UInt8(($0 * 7 + n) % 256) } : []
    let halves: [UInt16] = depth ? (0..<(w * h)).map { UInt16(($0 * 131 + n) % 65536) } : []
    return KeyframeRecord(photo: photo, sharpness: 123.456 + Float(n), fx: 211.1, fy: 211.2, cx: 127.5, cy: 95.5,
                          worldToCamera: pose, cameraPosition: [Float.pi, -1e-7, 3e30],
                          rgb: colours, depth: halves)
}
let records = [record(0, photo: 0, depth: true, rgb: true), record(1, photo: -1, depth: true, rgb: true),
               record(2, photo: 1, depth: false, rgb: true), record(3, photo: 2, depth: true, rgb: false)]
let kfURL = root.appendingPathComponent("keyframes.bin")
do {
    let writer = try KeyframeFile.Writer(url: kfURL, width: w, height: h, count: records.count)
    for r in records.prefix(2) { try writer.append(r) }
    check(!fm.fileExists(atPath: kfURL.path), "nothing is at the final name while writing")
    for r in records.dropFirst(2) { try writer.append(r) }
    try writer.finish()
    check(fm.fileExists(atPath: kfURL.path), "the file is in place after finish")
    var back: [KeyframeRecord] = []
    let header = try KeyframeFile.read(kfURL) { back.append($0) }
    check(header == KeyframeFile.Header(width: w, height: h, count: records.count), "header read back")
    check(back == records, "every record reads back equal")
    let sameBits = zip(back, records).allSatisfy { pair in
        let a = pair.0.worldToCamera.map { $0.bitPattern } + pair.0.cameraPosition.map { $0.bitPattern }
        let b = pair.1.worldToCamera.map { $0.bitPattern } + pair.1.cameraPosition.map { $0.bitPattern }
        return a == b && pair.0.sharpness.bitPattern == pair.1.sharpness.bitPattern && pair.0.fx.bitPattern == pair.1.fx.bitPattern
    }
    check(sameBits, "floats read back bit for bit (signed zero, denormal, large values)")
    var photosOnly: [KeyframeRecord] = []
    try KeyframeFile.read(kfURL, include: { $0 >= 0 }) { photosOnly.append($0) }
    check(photosOnly.map { $0.photo } == [0, 1, 2] && photosOnly == records.filter { $0.photo >= 0 }, "photos-only reading skips the others")

    // A cut-off file is refused before anything is handed out.
    let bytes = try Data(contentsOf: kfURL)
    let cutURL = root.appendingPathComponent("cut.bin")
    try bytes.prefix(bytes.count - 100).write(to: cutURL)
    var handed = 0
    var threw = false
    do { try KeyframeFile.read(cutURL) { _ in handed += 1 } } catch { threw = true }
    check(threw && handed == 0, "a cut-off file is refused and nothing is handed out")
    var damaged = bytes
    damaged[0] = 0
    try damaged.write(to: cutURL)
    threw = false
    do { try KeyframeFile.read(cutURL) { _ in } } catch { threw = true }
    check(threw, "a wrong magic number is refused")
    var badCount = bytes
    badCount[16] = 9      // count in the header no longer matches the records or the end marker
    try badCount.write(to: cutURL)
    threw = false
    do { try KeyframeFile.read(cutURL) { _ in } } catch { threw = true }
    check(threw, "a header count that does not match is refused")
    threw = false
    do { try KeyframeFile.read(root.appendingPathComponent("missing.bin")) { _ in } } catch { threw = true }
    check(threw, "a missing file throws")

    // Wrong sizes and counts.
    let other = root.appendingPathComponent("other.bin")
    let w2 = try KeyframeFile.Writer(url: other, width: w, height: h, count: 1)
    var wrong = records[0]
    wrong.rgb.removeLast()
    threw = false
    do { try w2.append(wrong) } catch { threw = true }
    check(threw, "a record with the wrong image size is refused")
    threw = false
    do { try w2.finish() } catch { threw = true }
    check(threw, "finishing with fewer records than announced is refused")
    w2.cancel()
    check(!fm.fileExists(atPath: other.path), "a cancelled file never appears")
    let partials = (try? fm.contentsOfDirectory(atPath: root.path))?.filter { $0.hasSuffix(".partial") } ?? []
    check(partials.isEmpty, "a cancelled write leaves no temporary file")

    // Rewriting replaces the old file.
    let again = try KeyframeFile.Writer(url: kfURL, width: w, height: h, count: 1)
    try again.append(records[2])
    try again.finish()
    var single: [KeyframeRecord] = []
    try KeyframeFile.read(kfURL) { single.append($0) }
    check(single == [records[2]], "writing again replaces the file")

    // An empty scan (no keyframes) round-trips too.
    let empty = try KeyframeFile.Writer(url: other, width: w, height: h, count: 0)
    try empty.finish()
    var none: [KeyframeRecord] = []
    let emptyHeader = try KeyframeFile.read(other) { none.append($0) }
    check(none.isEmpty && emptyHeader.count == 0, "an empty keyframe file round-trips")

    // Real size: 256 × 192, 50 keyframes with photo, colour and depth, streamed.
    let big = root.appendingPathComponent("big.bin")
    let bw = 256, bh = 192
    let pixels = bw * bh
    let bigWriter = try KeyframeFile.Writer(url: big, width: bw, height: bh, count: 50)
    for n in 0..<50 {
        let r = KeyframeRecord(photo: Int32(n), sharpness: 1, fx: 1, fy: 1, cx: 1, cy: 1,
                               worldToCamera: [Float](repeating: Float(n), count: 16), cameraPosition: [1, 2, 3],
                               rgb: [UInt8](repeating: UInt8(n), count: pixels * 3), depth: [UInt16](repeating: UInt16(n), count: pixels))
        try bigWriter.append(r)
    }
    try bigWriter.finish()
    let size = (try fm.attributesOfItem(atPath: big.path)[.size] as? Int) ?? 0
    let expected = 20 + 8 + 50 * (4 + 20 + 64 + 12 + 4 + pixels * 3 + 4 + pixels * 2)
    check(size == expected, "file size is exactly header + records + end marker (\(size) bytes)")
    var count = 0
    var ok = true
    try KeyframeFile.read(big) { r in
        if r.rgb.first != UInt8(count) || r.depth.last != UInt16(count) || r.worldToCamera[5] != Float(count) { ok = false }
        count += 1
    }
    check(count == 50 && ok, "a full-size file reads back in order")
} catch {
    check(false, "keyframe file tests ran: \(error)")
}

// MARK: 8. Camera file

print("Camera file")
do {
    let cams = [CameraRecord(keep: true, worldToCamera: (0..<16).map { Float($0) * 0.5 }, cameraPosition: [1, -0.0, 3]),
                CameraRecord(keep: false, worldToCamera: (0..<16).map { -Float($0) }, cameraPosition: [0.1, 0.2, 0.3])]
    let data = CameraFile.encode(cams)
    let back = try CameraFile.decode(data)
    check(back == cams, "camera records round-trip")
    check(back[0].cameraPosition[1].bitPattern == (-0.0 as Float).bitPattern, "camera floats are exact")
    check(try CameraFile.decode(CameraFile.encode([])).isEmpty, "no cameras round-trips")
    var threw = false
    do { _ = try CameraFile.decode(data.prefix(data.count - 4)) } catch { threw = true }
    check(threw, "a cut-off camera file is refused")
    let url = root.appendingPathComponent("cameras.bin")
    try CameraFile.write(cams, to: url)
    check(try CameraFile.read(url) == cams, "camera file written and read")
} catch {
    check(false, "camera file tests ran: \(error)")
}

try? fm.removeItem(at: root)

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All processing state checks passed")
