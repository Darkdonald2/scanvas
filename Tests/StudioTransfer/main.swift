// Checks the Foundation-only part of automatic sending to Scanvas Studio (plan G2). Built and run by CI on a Mac:
//   swiftc -O App/Sources/Process/StudioSendLogic.swift Tests/StudioTransfer/main.swift -o studio-transfer-test && ./studio-transfer-test
//
// 1. When discovery may start (the local network prompt must not appear for people who never use raw or Studio).
// 2. The automatic send decision: setting, foreground, Studio found, code saved, refused code, busy, pending.
// 3. Which Studio is chosen. 4. Which files are sent given what Studio has. 5. Percent and status texts.
// 6. studio-send.json round trip, missing and damaged files, and no write into a deleted scan folder.

import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

// 1. Discovery triggers
print("Discovery")
check(StudioSendRules.shouldDiscover(.rawScanFinished, autoSend: false, pendingCount: 0), "a raw scan finishing looks for Studio")
check(StudioSendRules.shouldDiscover(.transferScreenOpened, autoSend: false, pendingCount: 0), "opening Send to computer looks")
check(!StudioSendRules.shouldDiscover(.appActivated, autoSend: false, pendingCount: 3), "launch with automatic sending off never looks")
check(!StudioSendRules.shouldDiscover(.appActivated, autoSend: true, pendingCount: 0), "launch with nothing pending never looks")
check(StudioSendRules.shouldDiscover(.appActivated, autoSend: true, pendingCount: 1), "launch with a pending scan looks")
check(!StudioSendRules.shouldDiscover(.pendingPageOpened, autoSend: false, pendingCount: 1), "a page with automatic sending off doesn't look")
check(StudioSendRules.shouldDiscover(.pendingPageOpened, autoSend: true, pendingCount: 1), "a pending scan's page looks")

// 2. Automatic send decision
print("Automatic send")
let pending = StudioSendRecord(pending: true, transfer: "T1")
func may(_ r: StudioSendRecord?, auto: Bool = true, front: Bool = true, found: Bool = true, code: String = "1234", busy: Bool = false) -> Bool {
    StudioSendRules.mayAutoSend(r, autoSend: auto, inForeground: front, studioFound: found, code: code, busy: busy)
}
check(may(pending), "pending, on, in front, Studio found, code saved: send")
check(!may(pending, auto: false), "setting off: don't send")
check(!may(pending, front: false), "in the background: don't send")
check(!may(pending, found: false), "no Studio: don't send")
check(!may(pending, code: ""), "no pairing code: don't send")
check(!may(pending, code: "   "), "blank pairing code: don't send")
check(!may(pending, busy: true), "another send running: wait")
check(!may(nil), "no record (old scan, or already sent): don't send")
check(!may(StudioSendRecord(pending: false, transfer: "T2")), "a Send now that didn't finish is not retried by itself")
var refused = pending
refused.refusedCode = "1234"
check(!may(refused, code: "1234"), "the code Studio refused is not tried again")
check(!may(refused, code: " 1234 "), "the refused code with spaces is still the same code")
check(may(refused, code: "5678"), "a new code is tried")

// 3. Choosing a Studio
print("Choosing")
check(StudioSendRules.choose(names: [], lastName: "Mac") == nil, "none found: nil")
check(StudioSendRules.choose(names: ["Zed", "Mac", "Alpha"], lastName: "Mac") == 1, "the last one used when it is there")
check(StudioSendRules.choose(names: ["Zed", "Alpha", "Mid"], lastName: "Mac") == 1, "otherwise the first by name")
check(StudioSendRules.choose(names: ["Only"], lastName: nil) == 0, "a single Studio")

// 4. Files to send
print("Files")
let files: [(path: String, size: Int64)] = [("capture.json", 900), ("images/000000.jpg", 4_000_000),
                                            ("depth/000000.bin", 196_608), ("frames.jsonl", 12_000)]
let all = StudioSendRules.filesToSend(files, receiverHas: [:])
check(all.map { $0.path } == files.map { $0.path }, "Studio reports nothing (today's receiver): every file, in order")
let some = StudioSendRules.filesToSend(files, receiverHas: ["images/000000.jpg": 4_000_000, "frames.jsonl": 11_000,
                                                            "other.bin": 5])
check(some.map { $0.path } == ["capture.json", "depth/000000.bin", "frames.jsonl"],
      "files Studio has at the same size are skipped; a different size is sent again")
let none = StudioSendRules.filesToSend(files, receiverHas: ["capture.json": 900, "images/000000.jpg": 4_000_000,
                                                            "depth/000000.bin": 196_608, "frames.jsonl": 12_000])
check(none.isEmpty, "everything there: nothing to send")

// 5. Percent and texts
print("Status")
check(StudioSendRules.percent(0.429) == 42, "42.9 % shows 42")
check(StudioSendRules.percent(0.9999) == 99, "100 % only when everything is sent")
check(StudioSendRules.percent(1) == 100, "done shows 100")
check(StudioSendRules.percent(-0.5) == 0 && StudioSendRules.percent(7) == 100, "clamped")
check(StudioSendRules.percent(.nan) == 0, "not a number shows 0")
check(StudioSendStatus.sending(computer: "Mac", fraction: 0.42, again: false).text == "Sending to Studio… 42%", "sending text")
check(StudioSendStatus.sending(computer: "Mac", fraction: 0.05, again: true).text == "Sending to Studio again… 5%", "retry text")
check(StudioSendStatus.notFound(lastName: nil).text == "Studio not found: send it later from the scan's page.", "not found text")
check(StudioSendStatus.notFound(lastName: "Mac").text.contains("(Mac)"), "not found names the last Studio")
check(StudioSendStatus.stopped(autoRetry: true).text.contains("sent again"), "stopped says it will be sent again")
check(!StudioSendStatus.stopped(autoRetry: false).text.contains("sent again"), "a stopped Send now doesn't promise a retry")
check(StudioSendStatus.sending(computer: "M", fraction: 0, again: false).busy && StudioSendStatus.looking.busy, "busy states")
check(!StudioSendStatus.sent(computer: "M").busy && !StudioSendStatus.failed("x").busy, "finished states are not busy")

// 6. The record file
print("Record file")
let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("studio-transfer-test-\(UUID().uuidString)", isDirectory: true)
try? fm.createDirectory(at: root, withIntermediateDirectories: true)
check(StudioSendRecord.load(in: root) == nil, "no file: no record")
var record = StudioSendRecord(pending: true, transfer: "ABC-123")
record.attempts = 2
record.refusedCode = "0007"
record.lastError = "x"
record.updated = Date(timeIntervalSinceReferenceDate: 786_000_000)
record.save(in: root)
check(StudioSendRecord.load(in: root) == record, "round trip")
check(fm.fileExists(atPath: root.appendingPathComponent("studio-send.json").path), "saved as studio-send.json")
try? Data("{ broken".utf8).write(to: StudioSendRecord.url(in: root))
check(StudioSendRecord.load(in: root) == nil, "a damaged file reads as no record")
StudioSendRecord.remove(in: root)
check(StudioSendRecord.load(in: root) == nil, "removed")
let gone = root.appendingPathComponent("deleted-scan", isDirectory: true)
record.save(in: gone)
check(!fm.fileExists(atPath: gone.path), "never creates a deleted scan's folder")
let fresh = StudioSendRecord(pending: true)
check(!fresh.transfer.isEmpty && fresh.transfer != StudioSendRecord(pending: true).transfer, "each record gets its own transfer id")
try? fm.removeItem(at: root)

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All Studio transfer checks passed")
