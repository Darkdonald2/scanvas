# Scanvas execution plan (iPhone app)

Written 30 November 2026 for whoever executes it next (planned: Claude Opus 5.5 in the same session).
Scanvas Studio (`studio/`) is **out of scope**: do not change it or its workflow. Read `HANDOVER.md` first;
this file says what to build, in what order, and how to know each piece is done.

## 0. Rules for every work package

1. **One work package (WP) = one branch = one pull request**, named `claude/<short-name>`. Keep them small
   enough that the owner can test each on the phone in a few minutes.
2. **GitHub only through `gh api` REST** (GraphQL is blocked). Open the PR with `POST /repos/Darkdonald2/scanvas/pulls`,
   merge with `PUT .../pulls/N/merge -f merge_method=squash`. After pushing a new branch, add it to
   `remote.origin.fetch`, `git fetch`, and `git branch --set-upstream-to`, or the session's stop hook complains.
3. **CI must be green before merging**: "Build IPA" (compiles the app, runs the stitcher test) and, when the
   workflow, `ci/` or `project.yml` change, "TestFlight" (archive check with Xcode 26). Read compile errors from
   the job log (`gh api repos/.../actions/jobs/<id>/logs`).
4. **Merging to `main` releases**: `Scanvas.ipa` on `latest`, a numbered `app-<date>-b<n>` release, and an
   automatic TestFlight upload. So merge only finished, compiling work.
5. **Nothing can be run on a device from here.** State that in every report. Where logic can be separated from
   ARKit/UIKit (geometry, graph building, image maths), put it in a file that needs only Foundation/simd/
   CoreGraphics and test it with a command-line test under `Tests/<Name>/main.swift`, compiled with `swiftc` in
   the "Build IPA" workflow the way `Tests/Panorama` is. This is the only real verification available.
6. **After each merge**: add an entry at the top of `HANDOVER.md` section 8 (what changed, where, what is
   untested), update section 9, and tick the WP in this file. Then give the owner a short list of things to
   check on the phone, and **wait for the report at each checkpoint** marked below before building on it.
7. **Every new behaviour that could make a scan worse gets a switch in `SettingsView`**, default on.
8. Swift type-checker: keep expressions short, give SIMD values explicit types, avoid tuple `if let`. The
   compiler has timed out on long arithmetic expressions in this codebase before.
9. Do not delete or rename existing project files or formats; old scans on the phone must still open.
   New fields in `Codable` models must be optional or have defaults.
10. Commit and PR attribution: use the lines given by the session's current reminder.

## 1. What already exists (do not rebuild)

The earlier plan document listed some of these as new. They are already in the app:

- Tap-to-measure in the 3D viewer (`Views/SceneViewer.swift`) and an AR tape measure (`Capture/MeasureView.swift`).
- Floor plan export to DXF, 3D DXF, DXF section, IFC, PDF/PNG plan, CSV (`Export/DXFWriter.swift`,
  `IFCWriter.swift`, `PlanRenderer.swift`, `Exporter.swift`).
- Mesh and point formats: OBJ, GLB, STL, PLY, PTS, XYZ, USDZ (`Export/MeshFormats.swift`, `SceneExport.swift`).
- Rename and delete of scans (`Storage/ProjectStore.swift`), raw transfer to Studio (`Views/RawTransferView.swift`).
- 360 Photo, Tour, spot guide, joystick viewer (`Panorama/`), Pipes mode (`Capture/Pipe*`, `Export/Pipe*`).

## 2. Order

| Phase | Work packages | Checkpoint with the owner |
| --- | --- | --- |
| A. Capture quality | A1 to A5 | after A2 and after A5 |
| B. Tour | B1 to B5 | after B2 and after B5 |
| C. 360 photo | C1 to C3 | after C3 |
| D. Measuring and quantities | D1 to D3 | after D3 |
| E. Library and everyday use | E1 to E4 | after E2 |
| F. Site inspection | F1 to F3 | after F2 |
| G. Sharing and output | G1 to G3 | after G3 |
| H. App Store readiness | H1 to H5 | before submitting |
| Later (not in this plan) | Studio work, Gaussian splats, whole-building merge, iCloud sync | |

Before starting Phase A, ask the owner for the result of the last on-phone checks if not yet given: dots take
the photo when in the circle, spot guide moves the right way, on-phone Space processing looks no worse.

---

## Phase A. Capture quality (Space mode)

Files: `Capture/MeshScanner.swift`, `Capture/MeshScanView.swift`, `Capture/RawRecorder.swift`,
`Process/SpaceProcessing.swift`, `Process/MeshCleaner.swift`.

### A1. Motion and distance warnings (done, PR #12)
- In the scanner's frame callback compute angular speed (as `PanoramaCaptureModel` does from successive
  forward vectors) and linear speed from camera positions. Warn "Move more slowly" above about 45°/s or
  0.8 m/s, with hysteresis (clear below 70% of the threshold) so the banner does not flicker.
- Distance: median of the centre 20% of `sceneDepth`. "Move closer" beyond 4.0 m, "Too close" under 0.3 m.
- Skip saving a keyframe photo while the fast warning is active (blurred photos hurt texturing); count skipped.
- One banner at a time, priority: tracking lost > too fast > distance. Reuse the style of `PanoGuide`.
- Done when: compiles; thresholds are constants at the top of the file; setting "Capture warnings" exists.

### A2. Keep the first seconds (done, PR #13)
- Problem: about the first 40 keyframes of a scan are dropped by alignment because tracking is still settling.
- Do not record keyframes or raw frames until tracking has been `.normal` for 1.5 s continuously **and** the
  mesh has at least a few hundred vertices. Show "Getting ready: move the phone slowly" (the raw capture
  already has `RawStatusBadge`; extend it, do not add a second indicator).
- After a tracking interruption apply the same 1.5 s hold before resuming.
- Exposure: also hold the first keyframe until the camera has stopped adjusting exposure. Read
  `ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera?.isAdjustingExposure` (and
  `isAdjustingWhiteBalance`); wait until both are false, but never longer than 2 s extra, so a flickering
  light cannot block the scan. This is for colour consistency between photos; it is not why frames are dropped
  (that test is depth against mesh). Log how long the exposure wait took.
- Done when: compiles; `processing` log line reports how many frames were held back.
- **Checkpoint**: owner scans one room; expected report "N photos dropped" near zero.

### A3. Coverage model (pure logic + test) (done, PR #14)
- New file `Process/Coverage.swift`, Foundation + simd only. Voxel hash of 10 cm cells keyed by integer
  coordinates. For each saved keyframe, sample depth points (reuse the down-sampled depth already produced for
  the refiner) and record per cell: best score so far, where score = f(distance, angle to normal, sharpness
  flag). Good ≥ 0.6, weak ≥ 0.25, else none. API: `add(points:normals:camera:sharp:)`, `state(at:) -> Level`,
  `summary(over vertices:) -> (good, weak, none)`.
- Test `Tests/Coverage/main.swift`: synthetic wall seen head-on at 1 m is good; at 5 m or 80° is weak; unseen is none.
- Add the test to the "Build IPA" workflow.

### A4. Coverage view while scanning (done, PR #18)
- Colour the live mesh by coverage. RealityKit's scene-understanding mesh cannot be recoloured per vertex, so
  draw an overlay: for each `ARMeshAnchor` build a `MeshResource` from its geometry with a vertex-colour or,
  simpler and cheaper, split faces into three sub-meshes by level and give each an `UnlitMaterial` with alpha
  (green 0.25, amber 0.35, none = no overlay). Rebuild an anchor's overlay only when that anchor updates **and**
  at most 3 anchors per frame, at most 4 rebuilds a second in total.
- Toggle button on the scan screen (eye icon), default on; setting to disable entirely.
- Performance guard: if the frame callback takes more than 12 ms on average over 2 s, halve the rebuild rate.
- Done when: compiles; overlay code is isolated in one type (`CoverageOverlay`) so it can be removed if it
  proves too heavy on the phone.

### A5. Finish check and small-hole fill (done, PR #22)
- On Finish, show coverage summary ("82% well covered, 11% weak, 7% not photographed") from A3 over the final
  mesh, with "Keep scanning" and "Finish anyway".
- Hole fill in `MeshCleaner`: find boundary loops (edges with one face). Fill a loop only if all hold: ≤ 40
  edges, bounding diameter ≤ 0.25 m, and the loop is planar (max distance from its best-fit plane ≤ 2 cm).
  Fill with a triangle fan from the centroid. Mark filled faces so the texturer treats them as untextured-OK
  (they take the push-pull filled colour). This is pure logic: put it in a simd-only file with a test
  (`Tests/HoleFill/main.swift`: a plane with a square hole is closed; a large or non-planar hole is left).
- Setting "Fill small holes", default on.
- **Checkpoint**: owner rescans the Space 3 room; compare untextured share and visible holes with before.

---

## Phase B. Tour

Files: `Panorama/Tour.swift`, `Panorama/PanoramaCapture.swift`, `Panorama/PanoramaViewer.swift`.

### B1. Links along the walked path (done, PR #15)
- While `phase == .walking`, record the camera position every 0.25 m into the tour (`path: [[Float]]?`
  per leg, stored in `tour.json` as an optional `legs: [Leg]` with `from`, `to`, `points`).
- New link rule in `Tour.links(of:)`: (1) stops joined by a recorded leg are always linked; (2) two other
  stops are linked only if within 5 m, |dy| < 1.2 and the straight segment between them stays within 0.6 m of
  some recorded path point along its whole length (sampled every 0.25 m). Old tours without legs keep the
  current distance rule.
- Pure logic in a simd-only file `Panorama/TourGraph.swift` with `Tests/TourGraph/main.swift`: an L-shaped
  walk around a corner links consecutive stops but not the two ends through the wall.
- Draw the walked path under the dots in `TourMap`.

### B2. Retake or delete a stop (done, PR #17)
- In `TourDetailView`, long-press a stop on the map: "Retake" and "Delete".
- Delete: remove the stop and its folder, drop its legs, join its two neighbours with a direct link flag.
- Retake needs a live session, which has no shared world map with the old one. So: Retake opens capture for a
  single stop; the owner stands on the spot; the new stop **keeps the old position and yaw offset**. To keep
  the heading consistent, ask the user to face the same way as a shown thumbnail (the old panorama's centre
  crop) when starting; store the new `rotation` relative to that. Say plainly in the UI that position is kept
  from the original.
- **Checkpoint**: owner checks arrows around a corner and retakes one stop.

### B3. Share a tour as a web page (done, PR #20)
- Export folder: `index.html`, `tour.json`, `stops/NN.jpg` (re-encoded at 4096 wide, quality 0.8), zipped
  with the existing `Exporter.zipFolder`.
- `index.html` is self-contained (no CDN, works from `file://` and from any static host): a small WebGL
  equirectangular viewer written by hand (one sphere, drag to look, pinch/scroll to zoom, device-orientation
  optional), floor arrows from the link list, a mini-map, cross-fade between stops. Keep it under about 400
  lines of plain JS; store it as a resource string or a bundled file `App/Resources/TourViewer.html`.
- Chrome blocks `fetch` of local files: embed `tour.json` into the HTML at export time instead of fetching it.
- Verify in this workspace with the pre-installed Playwright + Chromium: build a fake 3-stop tour from
  generated images, open `index.html`, screenshot, click an arrow, screenshot again. This one **can** be
  tested here; do it.
- Add `.tour` to `Exporter` (currently returns `[]`) with format `tourWeb`.

### B4. Floors (done, PR #26)
- Cluster stop heights (1D, gap > 1.8 m starts a new floor). `floor: Int?` per stop. Map shows one floor at a
  time with a switch; links between floors are drawn as a stairs icon. Viewer and web export honour it.

### B5. Add stops to an existing tour (done, PR #26)
- Reopen capture on an existing tour: the owner stands on a chosen existing stop facing the thumbnail
  direction (same mechanism as B2), taps "I'm here"; that fixes the transform between the new session and the
  tour's coordinates (translation + yaw). New stops are converted into tour coordinates on save.
- Also try `ARWorldMap`: save it at the end of capture (`worldmap.bin`, optional) and offer relocalisation
  first; fall back to the manual method after 10 s. Keep the manual path as the reliable one.
- **Checkpoint**: owner extends a tour and shares it as a web page to another device.

---

## Phase C. 360 photo

Files: `Panorama/PanoramaCapture.swift`, `Panorama/PanoramaStitcher.swift`.

### C1. Bright-window handling (done, PR #25)
- Exposure is locked after the first photo, which blows out windows. At each dot, read the frame's luminance
  histogram; if more than 8% of pixels are clipped, take a second photo at −2 EV (unlock, set
  `exposureTargetBias`, wait for `isAdjustingExposure == false` or 0.6 s, capture, restore the lock).
- Store as `shot_NN_dark.jpg` with `"dark": true` in `shots.json` (optional field). In the stitcher, before
  projection, fuse the pair per pixel: weight the dark photo where the normal one is above 0.85 luminance,
  smooth the weight map (box blur 15 px at full size). Both frames share one pose (the normal photo's); the
  phone must be held still, so only take the second while `speed < 12°/s`, else skip it.
- Stitcher test: add a synthetic case with a clipped region to `Tests/Panorama/main.swift`.

### C2. Clean floor patch (done, PR #25)
- The bottom of the sphere shows feet and shadow. After stitching, for pitch below −70° fill from the
  surrounding ring: take the ring at −62° to −70°, and fill inward with a polar push-pull (the texturer's
  push-pull idea applied in a polar-projected square of the nadir). Option "Floor patch": Off / Blur / Logo
  disc (a plain dark disc with the scan name). Default Blur.

### C3. Share and sizes (done, PR #25)
- Share sheet for the panorama with size choice (full, 4096, 2048); GPano XMP is already written, keep it on
  the resized copies. Gravity levelling: the capture's yaw/pitch come from ARKit, which is gravity-aligned, so
  only verify the horizon line in the stitcher test rather than adding correction.
- **Checkpoint**: owner takes a 360 facing a daylight window.

---

## Phase D. Measuring and quantities

### D1. Saved measurements (done, PR #16)
- `measurements.json` per project: `[{id, a, b, label?}]` in model coordinates. The viewer's tap-to-measure
  gains "Save", a list sheet, rename, delete. Saved lines are drawn when the list is open.
- Height mode: tap one point; cast up and down along Y against the mesh to get floor-to-ceiling height.

### D2. Area and volume (done, PR #19)
- Room scans: floor area from the plan polygon(s), wall area per wall minus openings, volume = area × height.
  Add to the project page and to the CSV export.
- Space scans: floor area = area of near-horizontal faces within 15 cm of the lowest dominant height
  (histogram of face heights weighted by area); volume by signed tetrahedra only if the mesh is closed enough
  (boundary edge share < 2%), otherwise show "not available: the scan has openings". Label all Space numbers
  "approximate". Pure logic with a test (unit cube → 1 m², 1 m³).

### D3. E57 and measurement export (done, PR #19 and 31)
- E57 is a binary format with an XML section; write the minimal single-scan form (Cartesian XYZ + RGB, no
  compression). If it cannot be verified against a reader in this workspace (try `pip install pye57` in the
  Python 3.12 venv), **do not ship it**; say so and leave PLY/PTS as the point-cloud route.
- Measurements: add to DXF (lines + text on layer `MEASURE`) and CSV.
- **Checkpoint**: owner compares three saved measurements with a tape.

---

## Phase E. Library and everyday use

### E1. Folders, search, notes (done, PR #21)
- `ScanProject` gains optional `folder: String?`, `notes: String?`, `place: String?`. Home gets a search field
  (name, notes, folder), a folder filter row, and "Move to folder" in the context menu. No nested folders.

### E2. Processing in the background (done, PR #27)
- Space processing currently needs the app in front. Use `UIApplication.beginBackgroundTask` to finish short
  work, and for long work `BGProcessingTask` (`BGTaskScheduler`, identifier in `Info.plist`
  `BGTaskSchedulerPermittedIdentifiers`, `UIBackgroundModes: processing`). Make `SpaceProcessing` resumable at
  stage boundaries (mesh cleaned / cameras refined / textured) by writing stage outputs to the project folder.
- Local notification when done (`UNUserNotificationCenter`, ask permission at first use).
- iOS decides when background tasks run, so the honest behaviour is: continues if the system allows, and
  always resumes from the last stage when the app is reopened. Say this in the UI text.
- **Checkpoint**: owner starts processing, leaves the app, returns.

### E3. Low light (done, PR #21)
- From `ARFrame.lightEstimate.ambientIntensity`: below about 150 lumens show "Too dark for good photos" with a
  torch button (`AVCaptureDevice.torchMode` on `configurableCaptureDeviceForPrimaryCamera`). In Space, 360 and Tour.

### E4. Arabic interface (done, PR #34)
- Move user-facing strings to a String Catalog (`Localizable.xcstrings`), add `ar`. SwiftUI mirrors layout
  automatically; check custom drawing that assumes left-to-right (`TourMap`, `SpotGuide`, joystick position).
  Do this late in the phase so earlier WPs do not churn the strings. Numbers and units stay Western digits.
  Translation is machine-made: tell the owner to review the wording.

---

## Phase F. Site inspection

### F1. Pinned notes (done, PR #24)
- `notes.json`: `[{id, position, normal, title, text, photo?, severity?, date}]`. In the viewer: "Add note"
  mode, tap a point, sheet with title, text, severity (Info / Minor / Major), photo from camera or library
  (stored in `Notes/<id>.jpg`). Pins are billboards coloured by severity; tapping opens the note.

### F2. Inspection report (PDF) (done, PR #24)
- `UIGraphicsPDFRenderer`, A4: cover (scan name, date, place, thumbnail), overview render of the model with
  numbered pins (SceneKit `snapshot()` from a top view and one perspective view), then one block per note:
  number, title, severity, text, photo, a close-up render looking at the pin, and its coordinates. Then saved
  measurements and D2 quantities. Add as export format `inspectionPDF`.
- **Checkpoint**: owner makes a report from a real scan.

### F3. Compare two scans (done, PR #33)
- Pick two Space scans. Align: coarse by matching floor planes and gravity, then point-to-plane ICP reusing
  the grid/ICP code in `CameraRefiner.swift` (extract the shared parts; do not copy). Colour scan B's vertices
  by distance to scan A: green < 2 cm, amber < 5 cm, red beyond, grey where A has no surface within 30 cm.
  Manual fallback when ICP fitness is low: the user taps 3 matching points in each.
- Pure logic test: a mesh and a copy shifted 3 cm on one wall.
- This is the riskiest item in the plan. If alignment is unreliable in the test, stop and report rather than ship.

---

## Phase G. Sharing and output

### G1. Fly-through video (done, PR #29)
- Path: for tours, the stop sequence; for Space scans, keyframes the user sets in the inside view ("Add view").
  Catmull-Rom between them. Render with `SCNRenderer` off-screen into `AVAssetWriter` (H.264, 1080p, 30 fps).
  Progress and cancel. Memory: reuse one pixel buffer pool.

### G2. Automatic transfer to Studio (done, PR #30)
- App side only (Studio is out of scope): when a raw capture finishes and a Studio was seen on Bonjour in the
  last session, offer "Send now" on the finish screen and add a setting "Send raw scans automatically on Wi-Fi".
  Reuse `RawTransferView`'s sender; make it resumable only if the existing protocol already supports ranges;
  if it needs a Studio change, note it for later and do not change `studio/`.

### G3. View in the room (AR) (done, PR #29)
- Object and Space models placed with `ARView` on a tapped plane at real scale (`ModelEntity` from the USDZ
  the app already writes), with rotate and move gestures. Quick Look (`QLPreviewController` with the USDZ) is
  the low-risk first step; ship that first, custom placement second.
- **Checkpoint**: owner tries video and AR view.

---

## Phase H. App Store readiness (only when the owner decides to go public)

### H1. Network permission (done, PR #28)
- Replace `NSAllowsArbitraryLoads: true` with `NSAllowsLocalNetworking` only. Check every `URLSession` use
  still works over plain HTTP to a local address (it should: local networking is exempt).

### H2. Non-LiDAR devices (done, PR #28)
- `ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)` and `RoomCaptureSession.isSupported`:
  hide or explain Room, Space and Pipes on devices without LiDAR; 360 Photo and Tour work everywhere.

### H3. First-run guide and privacy (done, PR #28)
- Three screens on first launch (what each mode is for; LiDAR needs a Pro iPhone or iPad; Studio is optional
  and free). Privacy policy: write `docs/privacy.html` (scans stay on the device; sent only to the user's own
  computer on the local network; no accounts, no analytics), host with GitHub Pages, link it in Settings.
  Verify the "no analytics" claim against the code before writing it.

### H4. iPad and versioning (versioning done, PR #28; iPad layout audit still open)
- iPad now rotates: check each screen's layout in landscape in code (fixed frames, `padding(.bottom, 30)`
  assumptions). Set `MARKETING_VERSION` from a single place and bump it per release (1.1.0 for Phase A, and so on).

### H5. Listing material (done, PR #28)
- Draft the store text (name, subtitle, description, keywords, review notes saying Studio transfer is
  optional). Screenshots must come from the owner's phone; list exactly which screens to capture.
- **Checkpoint**: owner reviews everything before any submission. Submitting is the owner's action.

---

## Known limits to state honestly in reports

- No phone change can be run here; "compiles" and "logic test passes" are the only evidence until the owner tests.
- A4 (coverage overlay) and E2 (background processing) depend on device behaviour and may need a second pass.
- F3 (compare) may not be reliable enough to ship.
- D3 (E57) ships only if a reader verifies the file.
- Studio-side improvements, Gaussian splats, whole-building merge and iCloud sync are deliberately left out.
