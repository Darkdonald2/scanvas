// Checks project.json compatibility and the home screen's search and folder rules (plan E1):
// App/Sources/Models/Project.swift and ProjectLibrary.swift. Built and run by CI:
//   swiftc -O App/Sources/Models/Project.swift App/Sources/Models/ProjectLibrary.swift Tests/Project/main.swift -o project-test && ./project-test

import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

// A project.json written before plan E1 (no folder, notes or place keys). Dates are JSONEncoder's default
// (seconds since 2001).
let old = """
{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Room 3","kind":"room","created":786000000.5,"summary":"4 walls"}
"""
let oldProject = try? JSONDecoder().decode(ScanProject.self, from: Data(old.utf8))
check(oldProject != nil, "an old project.json still decodes")
if let p = oldProject {
    check(p.name == "Room 3" && p.kind == .room && p.summary == "4 walls", "old fields are read")
    check(p.id.uuidString == "6F9619FF-8B86-D011-B42D-00C04FC964FF", "old id is kept")
    check(p.folder == nil && p.notes == nil && p.place == nil, "missing new fields are nil")
    // Saving it again without info leaves the new keys out, so it looks the same to an older app.
    let data = (try? JSONEncoder().encode(p)) ?? Data()
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    check(object["folder"] == nil && object["notes"] == nil && object["place"] == nil, "nil fields are not written")
}

// A new project.json with the fields.
let new = """
{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FE","name":"Tour 1","kind":"tour","created":786000000,"summary":"",
 "folder":"Site A","notes":"Ground floor\\nKeys at reception","place":"12 High Street"}
"""
let newProject = try? JSONDecoder().decode(ScanProject.self, from: Data(new.utf8))
check(newProject?.folder == "Site A", "folder is read")
check(newProject?.notes == "Ground floor\nKeys at reception", "multi-line notes are read")
check(newProject?.place == "12 High Street", "place is read")
if let p = newProject {
    let again = (try? JSONEncoder().encode(p)).flatMap { try? JSONDecoder().decode(ScanProject.self, from: $0) }
    check(again == p, "encode then decode gives the same project")
}

// Unknown kinds still fail as before (the store skips such folders); not changed by E1.
let bad = """
{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FD","name":"X","kind":"hologram","created":0,"summary":""}
"""
check((try? JSONDecoder().decode(ScanProject.self, from: Data(bad.utf8))) == nil, "unknown kind does not decode")

// Search: name, notes, place and folder; case and accents ignored; every word must match somewhere.
var a = ScanProject(name: "Café basement", kind: .space)
a.notes = "Water stain near the riser"
a.place = "Dubai Marina"
a.folder = "Tower B"
var b = ScanProject(name: "Kitchen", kind: .room)
b.place = "Rue de l'Église"
var c = ScanProject(name: "Roof", kind: .panorama)
c.folder = "tower b"
let all = [a, b, c]

check(ProjectLibrary.matches(a, query: ""), "empty search matches")
check(ProjectLibrary.matches(a, query: "   "), "blank search matches")
check(ProjectLibrary.matches(a, query: "cafe"), "search ignores accents (cafe finds Café)")
check(ProjectLibrary.matches(a, query: "BASEMENT"), "search ignores case")
check(ProjectLibrary.matches(a, query: "riser"), "search finds notes")
check(ProjectLibrary.matches(a, query: "marina"), "search finds place")
check(ProjectLibrary.matches(a, query: "tower"), "search finds folder")
check(ProjectLibrary.matches(a, query: "stain dubai"), "words may match different fields")
check(!ProjectLibrary.matches(a, query: "stain kitchen"), "every word must match")
check(ProjectLibrary.matches(b, query: "eglise"), "accents ignored in place (eglise finds Église)")
check(!ProjectLibrary.matches(b, query: "riser"), "no match is no match")

// Folders.
check(ProjectLibrary.clean("  ") == nil, "blank text is nil")
check(ProjectLibrary.clean(" Site A \n") == "Site A", "text is trimmed")
check(ProjectLibrary.folderName("tower B", existing: ["Tower B"]) == "Tower B", "same name apart from case joins the existing folder")
check(ProjectLibrary.folderName("Two\nlines", existing: []) == "Two lines", "folder name is one line")
check(ProjectLibrary.folderName("", existing: ["Tower B"]) == nil, "empty folder name is no folder")
let folders = ProjectLibrary.folders(in: all)
check(folders == ["tower b", "Tower B"] || folders == ["Tower B", "tower b"], "folders are listed once each (exact spelling)")
let sorted = ProjectLibrary.folders(in: [
    ScanProject(name: "1", kind: .room, folder: "Site 10"),
    ScanProject(name: "2", kind: .room, folder: "Site 2"),
    ScanProject(name: "3", kind: .room, folder: "Site 2"),
    ScanProject(name: "4", kind: .room),
])
check(sorted == ["Site 2", "Site 10"], "folders in Finder order, unused ones absent")

// Filter keeps the store's order.
check(ProjectLibrary.filter(all, folder: .all, query: "").map { $0.name } == ["Café basement", "Kitchen", "Roof"], "All shows everything in order")
check(ProjectLibrary.filter(all, folder: .unfiled, query: "").map { $0.name } == ["Kitchen"], "No folder shows only unfiled")
check(ProjectLibrary.filter(all, folder: .named("Tower B"), query: "").map { $0.name } == ["Café basement"], "a folder shows its scans")
check(ProjectLibrary.filter(all, folder: .named("Tower B"), query: "kitchen").isEmpty, "folder and search combine")

// Renaming a folder rewrites it on its projects only.
let renamed = ProjectLibrary.renamingFolder("tower b", to: "Tower C", in: all)
check(renamed.map { $0.name } == ["Roof"] && renamed.first?.folder == "Tower C", "rename changes only that folder's projects")
let merged = ProjectLibrary.renamingFolder("tower b", to: "TOWER B", in: all)
check(merged.first?.folder == "Tower B", "renaming to another folder's name merges into it")
check(ProjectLibrary.renamingFolder("Tower B", to: "  ", in: all).isEmpty, "renaming to nothing changes nothing")
check(ProjectLibrary.renamingFolder("Tower B", to: "Tower B", in: all).isEmpty, "renaming to the same name changes nothing")

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All project checks passed")
