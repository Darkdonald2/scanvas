# Scanvas handover

Written 4 November 2026 for moving this project to a new account. It should let a new owner, or a new Claude
session, carry on without anything from the old one.

## 1. What this is

**Scanvas** is a free iPhone/iPad LiDAR scanning app, similar in spirit to Polycam but with no paywall. It has
two parts:

- **The iPhone app** (Swift/SwiftUI, iOS 17+). It covers Room (RoomPlan), Space (LiDAR mesh plus photo
  textures), Object (Object Capture), Photos-to-model, Measure, and **Pipes** (a drainage pipe survey). It exports
  DXF, IFC, OBJ, USDZ, GLB, STL, PLY, PTS, XYZ, PDF, PNG and CSV.
- **Scanvas Studio** (Python, macOS and Windows). It processes a *raw capture* from the phone into a denser,
  sharper textured model, and can send the result back to the phone over Wi-Fi.

### Current state (all working and tested)

| Area | State |
| --- | --- |
| Space scans on the phone | Good quality. Long scans no longer crash; memory was cut and texture pages are drawn one at a time. |
| Pipes mode | Built. The user had only lightly tested it at the time of writing. |
| Raw capture and Send to computer | Working. The user captured "Space 4" (462 frames) and sent it to Studio over Wi-Fi. |
| Studio processing | Working on real data after the non-manifold fix (see §8). It produced a textured OBJ/GLB for Space 4. |
| Getting the model back on the phone | Built, and tested against a simulated phone. Not yet confirmed on a real phone. |

## 2. Where things live

| What | Where |
| --- | --- |
| Source | GitHub repo `Darkdonald2/scanvas`, branch `main` (everything is committed there) |
| iPhone app download | Release **`latest`** → `Scanvas.ipa` (rebuilt on every push to `main` that touches the app) |
| Studio downloads | Release **`studio`** → `ScanvasStudio-mac-intel.zip`, `ScanvasStudio-windows.zip`, `ScanvasStudio-source.zip` |
| Copies in the old project | `/mnt/project-files/scanvas/Scanvas.ipa` and `scanvas-source.zip` (these won't move with the account; the repo is the source of truth) |
| Reference notes | `podium2-drainage-notes.md` (the user's earlier drainage drawing conventions; used only as reference for Pipes) |

## 3. Repository layout

```
project.yml                  XcodeGen project (Info.plist keys, bundle id, iOS 17)
make-ipa.command             Builds an unsigned Scanvas.ipa (used by CI; runs on any Mac with Xcode)
README.md                    Feature and export overview
HANDOVER.md                  This file
App/Sources/
  ScanvasApp.swift
  Capture/   MeshScanner (ARKit mesh, keyframes, photos), MeshScanView (Space UI), RawRecorder (raw capture),
             PipeTracer + PipeSurveyView (Pipes), RoomScanView, ObjectCapture, MeasureView
  Process/   SpaceProcessing (pipeline shared by Space and Pipes), Texturer (phone texturing),
             CameraRefiner (ICP), MeshCleaner (clean + orient to camera path), PipeGeometry, StudioImport
  Models/    MeshData, TexturedMesh, PipeSurvey, PlanModel, Project
  Export/    Exporter, DXFWriter, IFCWriter, MeshFormats, SceneExport, PipeExport, PipePlanRenderer, Plan*
  Views/     HomeView, ProjectDetailView, PipeDetailView, SceneViewer (inside/outside 3D), FloorPlanView,
             ExportView, SettingsView, RawTransferView (Send to computer)
  Storage/   ProjectStore (Documents/Scans/<uuid>/…)
studio/
  scanvas_studio/  capture.py (reads raw), pipeline.py (processing), texturing.py (texture bake + OBJ/GLB writers),
                   server.py (Wi-Fi receiver + Bonjour), app.py (Tk window), cli.py
  tests/           make_synthetic.py (synthetic room in raw format), evaluate.py (accuracy check)
  run_studio.py, requirements.txt, launch scripts for Mac/Windows, README.md, RELEASE_NOTES.md
.github/workflows/
  build-ipa.yml       iPhone app → release "latest"
  build-studio.yml    Studio for Intel Mac, Apple-silicon Mac, Windows → release "studio"
```

## 4. iPhone app architecture (the parts that matter most)

**Space scan flow:** `MeshScanner` runs ARKit scene reconstruction. While scanning it keeps:

- mesh anchors, including after interruptions;
- keyframes at 256×192 RGB plus half-precision depth and nearby anchor poses, capped at 700;
- sharp full-size photos written to `Keyframes/`.

On Finish, `SpaceProcessing.process` runs these steps in order:

1. clean (off by default);
2. Taubin smooth;
3. orient the faces toward the camera path (this stops the scan turning inside out);
4. vertex colours;
5. camera refinement (ICP, on by default);
6. `Texturer`: best photo per triangle, union-find charts, shelf packing into up to ten 4096² pages, per-photo
   brightness gains;
7. save `mesh.bin`, `textured.bin` and `tex_N.jpg`.

Each scan writes a `processing.txt` report (⋯ › Processing details). If the app is closed mid-way, the step it
reached and its memory use are shown on the next launch.

**Settings › Processing (testing):** compact textures (on), full-res photos (on), refine cameras (on), clean mesh
(off).

**Pipes:** `PipeTracer` aims using depth, snaps to the pipe centre line, measures size, and records fittings and
photos. The survey goes to `pipes.json`. Exports are PDF report, DXF (P-<SYSTEM> layers, double precision), IFC
(IfcFlowSegment), CSV and PNG. Alignment to drawing coordinates uses 1–2 reference points, a rotation and a floor
level.

**Raw capture** (Settings › Computer processing): `RawRecorder` writes about 6 frames a second (4 a second at 4K)
straight to disk in `Raw/`. With raw on, the phone only makes a coloured preview and leaves texturing to Studio.

**Send to computer** (scan ⋯ menu, raw scans only), in `RawTransferView`:

- Finds Studio with Bonjour (`_scanvas._tcp`), uploads file by file using the pairing code, and stores
  `Raw/studio-link.json`.
- Polls `/result/<transfer>` and offers **Get processed model** when Studio is done.
- The other routes are **Make a zip** and **Import processed model from Files** (.glb).
- `StudioImport` turns the GLB into `textured.bin` plus `tex_0.jpg`.

## 5. Raw capture format ("scanvas-raw", version 1)

Full table in `studio/README.md`. In short:

- `capture.json`;
- `frames.jsonl`, one line per frame with image/depth/confidence paths, intrinsics `[fx, fy, cx, cy]` in image
  pixels, `cameraToWorld` (4×4 column-major), exposure, light estimate, and nearby anchor poses;
- `images/*.jpg` at full camera resolution;
- `depth/*.bin` (float32 metres, 256×192) and `confidence/*.bin` (uint8 0–2);
- `anchors.json` (final anchor poses, used to undo drift), `arkit_mesh.ply`, and `pipes.json` / `project.json`
  when present.

Coordinates are ARKit's: Y up, metres, with the camera looking along −Z.

## 6. Studio pipeline

`pipeline.process` runs these steps:

0. Depth pixels on the outlines of things are dropped (`depth_edges`) wherever depth is fused or aligned.
1. **Drift correction:** frames are moved by how much their nearest anchor has moved since they were taken.
2. **Photo choice:** blur is judged relative to neighbouring frames, and the sharpest frame is kept per position.
3. **Fuse:** Open3D `VoxelBlockGrid` TSDF at 2 cm (Fast), 1 cm (High) or 6 mm (Ultra). Colour is at half
   resolution.
4. **Refine cameras:** point-to-plane ICP of each frame's high-confidence depth against a first-pass mesh, then
   fuse again. One pass helps; a second pass made it worse in tests.
5. **Clean:** remove clusters below max(0.05 m², 0.2 % of the area), then Taubin smoothing.
6. **Texture** (`texturing.py`; this replaces Open3D's own `project_images_to_albedo`, which bled colour through
   objects):
   - decimate to 200k / 600k / 1.2M triangles, split into 1–6 parts of equal area (one texture page each,
     about 1 mm per texel), then `make_manifold` and UVAtlas per part;
   - score each triangle against each photo, keeping the top 24. A photo only counts if nothing in the model is
     nearer within a few pixels (a depth picture of the model per photo) and the photo's own LiDAR depth agrees
     with the model there;
   - remove patches that several photos' LiDAR looked straight through (people walking by);
   - choose photos: as few as possible first, then a pass that weighs each photo's score against how many
     neighbours use the same photo;
   - per-photo brightness gains, then a smooth per-patch correction toward the colour the photos agree on;
   - rasterise texel→triangle ids with PIL, then sample every texel from its photo at full resolution;
   - fill the gaps between patches so no dark lines show at a distance;
   - on failure, retry with half the triangles (twice) before falling back to the coloured mesh only.
7. **Export:** `model_textured.obj/.mtl`, `model_textured.jpg` (or `model_textured_0..N.jpg` with several
   pages), `model_textured.glb` (unlit, textures embedded, one mesh part per page), `cameras.json` (aligned
   camera positions), `model_dense_colour.ply` and `point_cloud.ply`. Choosing Z up adds `phone_model.glb` in Y up. `processing.json`
   records the run.

On the synthetic room at High: about 2.5 minutes, about 3 GB peak memory, mean surface error about 7 mm. On the
user's real Space 4 at Ultra: 18.6 minutes and a 9.2M-triangle fusion. Recommend **High**.

Results go to `~/Scanvas Studio/Scans/`. Received raw scans are saved as `<name> <date>`, and results as
`<name> - model`. The pairing code is in `~/Scanvas Studio/pairing-code.txt`. The Wi-Fi server listens on port 8765
(it falls back to 8766/8767).

## 7. Build, release, install

**iPhone app:**

- CI (`build-ipa.yml`, macos-15) runs `make-ipa.command`, which uses XcodeGen and builds unsigned. It publishes
  `Scanvas.ipa` to release `latest`.
- Install with **AltStore or SideStore**, which sign the app with your own Apple ID. With a free Apple ID the app
  expires after 7 days, so refresh it in AltStore.
- `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml` is `com.yourname.scanvas`. Change it if you sign the app yourself
  in Xcode.

**Studio:**

- CI (`build-studio.yml`) runs a matrix of **`macos-15-intel` with `open3d==0.19.0`**
  and `windows-latest`.
- On each runner it generates a synthetic scan, processes it, evaluates the result, packages with PyInstaller
  (`--collect-all open3d`; plotly and dash must stay included because Open3D imports them), and smoke-tests the
  packaged app.
- It then publishes to release `studio`: the release is created first, then each file is uploaded with retries,
  because GitHub returned HTTP 500 when everything was uploaded in one call.
- **Intel pin:** Open3D 0.20 has no Intel Mac wheels, and 0.19.0 is the last version with them (universal2,
  Python 3.12). Keep this pin for Intel until the user no longer needs Intel.
- Unsigned app: on a Mac, right-click › Open the first time. On Windows, allow it on private networks so the
  phone can reach it.
- From source: `pip install -r studio/requirements.txt` then `python studio/run_studio.py`, or use the
  double-click launchers in `studio/`.

**Commits:** the old sessions committed as `Claude <noreply@anthropic.com>` with a Co-Authored-By footer. Pushes
to `main` trigger the builds. Studio-only changes don't rebuild the ipa.

## 8. Recent fixes (newest first)

- **F3 compare two scans (PR #33) and E4 Arabic interface (PR #34)** (5 December 2026; not run on a phone).
  - *Compare*: Space scan ⋯ › Compare with another scan…; the page's scan is coloured by distance to the picked
    one (green < 2 cm, amber 2 to 5 cm, red beyond or new, grey where the first never reached).
    `Process/ScanCompare.swift` (floor height, wall-direction histogram, plan cross-correlation, then ICP; an
    ambiguous result is "uncertain" and opens a 3-point hand alignment), `Views/CompareUI.swift`. The grid and
    solver moved from `CameraRefiner` to `Process/SurfaceIndex.swift` (bit-identical, checked by
    `Tests/ScanCompare`). Tested only on synthetic rooms; real pairs drift between sessions.
  - *Arabic*: `App/Resources/Localizable.xcstrings` (859 keys, machine-made, needs a native speaker's review)
    and `ar.lproj`/`en.lproj` `InfoPlist.strings`. Regenerate with `python3 Tests/Localization/make_catalog.py`
    (Arabic text and glossary in `Tests/Localization/ar.py`; it fails if a new key has no Arabic). New
    user-facing strings: literals in `Text`/`Button`/`Label` are picked up; `String` values need
    `String(localized:)`, or `NSLocalizedString` in files compiled into the command-line tests. Exports,
    processing.txt, saved summaries, default names, the web tour viewer and the privacy page stay English.
    Maps, spot guide, reticle, joystick maths, AR labels and the floor plan are forced left-to-right. Check by
    setting iPhone Settings › Scanvas › Language › Arabic.
- **Plan execution, 5 December 2026 (PRs #14 to #31).** Built by parallel agents, each reviewed before merge;
  **none of it has been run on a phone**. `PLAN.md` marks what is done. Backup of the last phone-tested app:
  branch `backup/before-plan`, release `app-2026.11.30-b57`, TestFlight build 11. Summary by area (details are
  in each PR's description):
  - *Capture (A3, A4, A5)*: `Process/Coverage.swift` (10 cm cells, best photo score per cell; fed per saved
    photo, and per recorded raw frame in raw mode), `Capture/CoverageOverlay.swift` + `Process/CoverageOverlayLogic.swift`
    (green/amber tint over the live mesh, eye button, self-throttling, triangles sent in both windings),
    `Process/FinishCheck.swift` + `Capture/FinishCheckSheet.swift` (sheet at Finish when ≥ 8 % unphotographed or
    ≥ 25 % weak), `Process/HoleFill.swift` (flat loops ≤ 40 edges and ≤ 0.25 m; never caps an outer border).
  - *Tour (B1 to B5)*: `Panorama/TourGraph.swift` (links follow walked legs; delete repairs legs; floors from
    heights; session-to-tour alignment), `Panorama/TourRetake.swift`, `Panorama/TourExtend.swift` (ARWorldMap
    `worldmap.bin` + manual "I'm here"), `Export/TourWebExport.swift` + `App/Resources/TourViewer.html`
    (self-contained web viewer; browser test `node Tests/TourViewer/run.js`, not in CI).
  - *360 (C1 to C3)*: second darker photo at blown-out dots, fused in `PanoramaStitcher`; nadir floor patch
    (Off / Blur / Disc); share sizes. Without dark photos and with the patch off the output is bit-identical
    to before (hash-checked in CI).
  - *Measuring (D1 to D3)*: `Models/SavedMeasurement.swift`, `Views/MeasurementsUI.swift`, height mode,
    `Process/Quantities.swift` + `Views/QuantitiesUI.swift`, measurements in CSV and DXF (layer `MEASURE`),
    `Export/E57Writer.swift` (byte-identical to `Tests/E57/e57_reference.py`, which three readers verified).
  - *Library (E1, E3)*: folder/notes/place on `ScanProject`, search and folder chips on Home,
    `Views/ProjectInfoSheet.swift`; `Capture/LowLight.swift` + `Capture/Torch.swift`.
  - *Processing (E2)*: steps mesh → refine → texture → finish with state in `processing.json` and inputs in
    `Scans/<id>/Processing/` (`Process/ProcessingState.swift`, `Process/BackgroundProcessing.swift`
    `ProcessingCenter`); BGProcessingTask; "Continue processing" banner; Settings › "Resume after leaving the
    app" (off = in memory as before). **First thing to test; switch it off if Space processing misbehaves.**
  - *Inspection (F1, F2)*: `Models/PinnedNote.swift`, `Views/NotesUI.swift`, `Export/InspectionReport.swift`,
    `Export/ReportLayout.swift`. One tap router in `SceneViewer`: pin → add note → measure.
  - *Sharing (G1 to G3)*: `Views/ARQuickLook.swift` (Quick Look; Space USDZ made on demand; metersPerUnit of
    SceneKit's writer unconfirmed), `Export/FlyThroughPath.swift` + `FlyThroughVideo.swift` + `Views/FlyThroughUI.swift`,
    `Process/StudioTransfer.swift` + `StudioAutoSend.swift` + `StudioSendLogic.swift` (Send now; automatic
    sending off by default; retries re-send everything because Studio has no have-check).
  - *Readiness (H1, H2, H3, H5, version 1.1.0)*: `NSAllowsArbitraryLoads` removed (typed dotted names are
    resolved to IPv4 in `Util/LocalAddress.swift`, called from `StudioTransfer.send`), `Util/DeviceSupport.swift`,
    `Views/WelcomeGuide.swift`, `docs/privacy.html` (+ bundled copy), `docs/app-store/`.
  - *TestFlight*: each run creates a development certificate; `ci/revoke_ci_certs.py` now revokes the
    API-created ones before and after signing (the account had hit its limit).
- **Exposure lock waits for the camera** (3 December 2026, review change to A2). The lock used to be applied as
  soon as tracking had been steady 1.5 s, which could freeze exposure half way through an adjustment. It is now
  applied when the A2 exposure wait ends (camera no longer adjusting, or the 2 s cap), and raw photos start
  0.5 s after that. Not run on a phone.
- **Keep the first seconds, plan A2** (3 December 2026). On a real scan about the first 40 of 507 phone
  photos were dropped by camera alignment because keyframes started as soon as tracking was `.normal`.
  `Capture/MeshScanner.swift`: new `CaptureStartLimits` enum at the top (tracking hold 1.5 s, at least 300 mesh
  vertices, exposure cap 2 s, exposure read every 0.25 s, safety net 6 s, raw 0.5 s after the lock). On-phone
  keyframes (and their photos) now wait until tracking has been normal for 1.5 s without a break, the mesh has
  at least 300 vertices (counted in the existing half-second stats pass) and exposure has settled: from the
  moment the tracking hold is met (which is also when the exposure lock is requested),
  `configurableCaptureDeviceForPrimaryCamera`'s `isAdjustingExposure` and `isAdjustingWhiteBalance` are read 4 times a second until
  both are false, or 2 s have passed. The exposure wait happens once per scan; after a tracking interruption only
  the 1.5 s tracking hold applies again. Safety net as for raw: if the hold is not met within 6 s of it starting,
  keyframes are recorded whenever tracking is normal until it is met (`keyframeGate`). Raw capture keeps its rule
  (2.0 s of steady tracking, i.e. 0.5 s after the lock, and its own 6 s safety net) and additionally waits for the
  mesh and exposure conditions, so it never starts earlier than before. `RawStatusBadge` (`MeshScanView.swift`)
  now covers both modes: with raw off and photo textures on it shows "Getting ready: move the phone slowly",
  then "Recording photos", and "Photos paused" after an interruption, from the same `rawState` (the raw text is
  now "Getting ready: move the phone slowly" too, and "Recording raw photos" as before). Pipes use the same
  `MeshScanner` and `RawStatusBadge`, so the hold and the badge apply there too; pipe tracing and its photos
  (`PipeTracer`) are not held. `Process/SpaceProcessing.swift`: `processing.txt` gets a "start hold" line
  (camera frames held back at the start and after interruptions, when keyframes began, exposure wait time and
  how it ended, whether the safety net fired). No new setting. Compiles in CI; not yet run on a phone.

- **Capture warnings, plan A1** (3 December 2026). Space scans now show one warning banner at a time:
  tracking problems first (ARKit's `trackingMessage`), then "Move more slowly", then "Move closer" / "Too close".
  `Capture/MeshScanner.swift`: limits are in `CaptureWarningLimits` at the top of the file (45°/s turning or
  0.8 m/s walking, cleared below 70 % of both; distance limits 4.0 m and 0.3 m, cleared 8 % back inside).
  Speeds are the smoothed `angularSpeed`/`linearSpeed` that `trackSpeed` already computes (unchanged, raw capture
  still uses them). Distance is the median of a 12 × 12 sample grid in the centre box of `sceneDepth` (box side
  44.7 % of width and height, i.e. 20 % of the area), read 4 times a second (`centreDepth`). Published
  `captureWarning` is set only when it changes. While "Move more slowly" shows, the keyframe's full-size photo
  is not saved (`photosSkippedTooFast`); the small 256×192 keyframe is still kept for vertex colour and the
  camera path. Raw capture (`RawRecorder`) is untouched: raw frames keep recording as before (in raw mode the
  phone saves no keyframe photos anyway). `processing.txt` gets a line with the skipped count.
  `Capture/MeshScanView.swift`: `CaptureWarningBanner` replaces the old "Slow down" and tracking capsules when
  the setting is on; with it off the screen is exactly as before. `Views/SettingsView.swift`: "Capture
  warnings" toggle under Space scans (`@AppStorage("captureWarnings")`, default on). Pipes use the same
  `MeshScanner` but leave `captureWarnings` off, so they are unchanged. Compiles in CI; not yet run on a phone.
- **Execution plan and TestFlight** (30 November 2026). `PLAN.md` holds the work packages for the iPhone app
  (Studio excluded), with rules, order and checkpoints; execute from there. TestFlight uploads work since
  28 November (`.github/workflows/testflight.yml`; `BUNDLE_ID` is read from Variables or Secrets). Changes to
  `.md` files alone no longer trigger an app build.
- **360 dots follow the phone; spot guide; numbered releases** (19 November 2026). The capture dots were
  fixed in the room 1.5 m from the starting point, but a photo was taken when the camera *direction* matched,
  so once the phone drifted 10–20 cm the dot on screen and the direction disagreed by several degrees and the
  user had to aim beside the dot. The dots now sit on a holder entity that is moved to the camera every frame
  (`PanoramaCaptureModel.holder`), so a dot is purely a direction; tolerance is 3.5°. The spot is fixed by the
  first photo (`spotFixed`), and `SpotGuide` (ring = spot, dot = phone, bar = height, range 30 cm) is always
  shown while capturing in 360 Photo and Tour; the "come back" warning starts at 25 cm. Not yet run on a phone.
  Both workflows now also publish each build as a numbered release (`app-<date>-b<run>`,
  `studio-<date>-b<run>`) that is never replaced; `latest` and `studio` still always hold the newest.
- **Tour mode** (17 November 2026). `Panorama/Tour.swift`. A tour is several 360s ("stops") captured in one
  ARKit session, so every stop has a position in the same world. Capture (`TourCaptureView`) reuses
  `PanoramaCaptureModel`, which can now run several stops in one session (`startIdle`, `beginStop`, `endStop`);
  between stops only tracking runs. Each stop's photos go to `Stops/NN/` with their own `shots.json`; the
  stop list is `tour.json` (`Tour`, `TourStop`: id, position, rotation, anchor, photos, stitched). An
  `ARAnchor` is left at each stop and read again at Finish, so corrections ARKit made to its map move the
  stops too (`rotation` is the anchor's turn about the vertical). Stops are stitched at the end
  (`TourBuilder.stitchAll`) with `centreYaw: 0`, so the middle of every panorama faces ARKit's -z and the
  viewer needs no per-stop heading. "Quick" stops use 20 photos (`quickLayout`), "Best" the usual 30. The
  project is saved as soon as capture starts, so finished stops survive a crash and can be stitched from the
  tour's page. Viewing: `TourNavigator` + `PanoSceneController`. Links between stops (`Tour.links`) are the
  stops before and after in capture order plus the nearest three within 5 m on the same level; there is no
  knowledge of walls. Floor arrows and discs are SceneKit nodes placed with an assumed eye height of 1.45 m.
  Compiles; nothing has run on a phone yet.
- **Joystick and shared 360 viewer** (same date). `PanoSceneController` (in `PanoramaViewer.swift`) replaces
  the old `PanoramaViewer`: two nested spheres for cross-fades, drag/pinch, CoreMotion, an on-screen
  `JoystickView`. In a single 360 the stick turns and zooms; in a tour, forward and back step to the stop
  lying that way (within 55° of the view direction).
- **Phone Space processing** (same date). `CameraRefiner` was rewritten: the old one accepted corrections
  under 5 cm only, but early photos of a real scan were 10–25 cm from where the mesh says. It now searches
  from 50 cm down to 3 cm on three grids, retries poor fits from their neighbours' corrections, and returns
  which photos to leave out of texturing. `studio/tests/phone_refiner_prototype.py` is the same algorithm in
  Python; on Space 3 it took the share of depth points on the mesh from 20–80 % to 80–97 % for the affected
  photos. `MeshScanner.correctedKeyframes` ignores mesh-anchor jumps over 30 cm. `Texturer`: 5×5 occlusion
  margin, and a per-patch gain toward the colour all photos agree on. None of this has run on a phone.
- **Studio quality pass** (same date), measured on Space 3 with `studio/tests/evaluate_real.py` (renders the
  result from the photos' positions and compares with the photos and the LiDAR; needs `cameras.json`, which
  Studio now saves). Changes: several texture pages (`Settings.pages_for`, about 1 mm per texel, up to 4 at
  High; `unwrap` splits the mesh with `split_pages` and unwraps each part; OBJ/GLB/`StudioImport`/
  `check_glb.py` handle several pages); 24 candidate photos per triangle and a fewest-photos pass plus a
  seam-weighted pass in `choose_photos` (seam edges 200k → about 100k); patches that several photos' LiDAR
  looked straight through are removed (`transient`); loose pieces under max(0.05 m², 0.2 %) are removed.
  Result on Space 3: difference from the photos 23.2 → 21.7, surface in front of the LiDAR 5.4 % → 4.4 %.
  Tried and dropped: a second camera-refinement pass (no gain: the ±6.5 mm per-photo depth offset is the
  LiDAR's own, not pose error), stricter fusion (confidence 2, weight 3: more holes, little gain), and
  `fill_holes` (it filled almost nothing and crashed on Windows/Open3D 0.20).
- **360 photo mode** (12 November 2026). `Panorama/PanoramaCapture.swift`: ARKit world tracking, 30 target
  dots (12 at 0°, 8 at ±45°, zenith, nadir) drawn as RealityKit spheres 1.5 m out; lining up within 2.5° and
  holding still for 0.4 s takes a `captureHighResolutionFrame`, saved as JPEG in `PanoShots/` with its
  intrinsics and camera-to-world rotation in `shots.json`. Exposure and white balance lock after the first
  photo. `PanoramaStitcher.swift` (Foundation/CoreGraphics/ImageIO/simd only): pairwise overlap matching on
  192 px tangent-plane patches (NCC), a least-squares solve for one small rotation per photo (3 rounds, outlier
  pairs dropped, reverted if it makes things worse), Brown-Lowe gain compensation, centre-weighted blending,
  push-pull fill of unseen areas, JPEG with GPano XMP. Output 8192×4096 (6144 on phones under 6 GB).
  `PanoramaViewer.swift`: custom inside-out sphere (same UV convention as the stitcher), drag/pinch, and a
  CoreMotion "move the phone" mode. CI compiles the stitcher with `Tests/Panorama/main.swift` and checks it
  against a synthetic scene before building the app.
- **Object Capture** (same date): the capture session is now released before `PhotogrammetrySession` runs
  (as in Apple's sample), start-up errors are shown, every state has a status, Apple's feedback is shown, and
  fewer than 10 photos is refused. Neither change has run on a phone yet.
- **Apple-silicon Studio build removed** (6 November 2026). The user only needs Intel, and GitHub's
  `macos-14` machines were unavailable, which blocked the whole Studio release. To bring it back, add
  `os: macos-14` / `asset: ScanvasStudio-mac-apple-silicon.zip` to the matrix in `build-studio.yml`.
- **Doubled walls from camera drift** (5 November 2026, second change). ARKit corrects its map during a scan
  but photos keep the position they were taken at, so early photos can be tens of centimetres off. Studio's
  old refinement only accepted corrections under 8 cm against a first pass that was itself doubled.
  `pipeline.align_to_phone_mesh` now slides every photo's depth onto `arkit_mesh.ply` first (coarse-to-fine
  ICP from 50 cm, starting from the previous photo's correction) and drops photos that fit nowhere. CI builds
  a synthetic scan whose first photos are 40 cm and 8° out and fails if the result isn't clean.
  Checked on the user's real Space 3 (529 photos) with a stand-in for Open3D's ICP (`MeshMatcher` is
  swappable for this): the first ~40 photos were 24 cm from the phone's mesh and ended under 1 cm, later
  blocks went from 4-11 cm to 1-2 cm, and 3 photos at the very start were dropped. The same scan showed
  that mesh anchors are sometimes re-created a metre away, so `capture._correct_drift` now ignores
  mesh-anchor corrections over 30 cm.
- **Raw capture changes** (same change): the app drops an `ARAnchor` on the camera's path about once a second
  and saves the nearest three per frame (`poseAnchors`) plus their final poses (`pose_anchors.json`); Studio
  prefers these over mesh anchors for drift correction. Raw photos now start only after tracking has been
  steady for 2 s (after the exposure lock at 1.5 s) and pause the same way after tracking is lost, photos
  taken while turning faster than about 70°/s are skipped, and each frame records mapping state and speeds.
  The scan screens show what raw capture is doing (`MeshScanner.rawState`, `RawStatusBadge`): a yellow
  "Getting ready" badge while waiting, a green "Recording raw photos" badge with a haptic tap when it starts,
  and an orange badge when it pauses. Safety net: if tracking hasn't settled after 6 s, recording starts
  anyway whenever tracking is normal. Finish refuses to save a raw scan with no photos.
  None of the capture changes has been tried on a phone yet.
- **The phone couldn't import Studio's GLB** (5 November 2026). `write_glb` built the `bufferViews` table but
  never put it in the file, so no program could read Studio's GLBs and the phone refused them. Fixed in Studio;
  CI now reads the GLB back (`studio/tests/check_glb.py`). The phone's `StudioImport` also rebuilds the table
  for files made by the old Studio, checks every offset, reads PNG textures, and the import screen now always
  shows progress and errors.
- **Studio texture quality** (same date), found by re-baking the user's Space 4 (see the comparison in the pull
  request). Old problems: silhouettes of people and furniture painted onto the walls behind them, and plain
  walls made of visibly different rectangles. Now a photo may only paint a surface if (a) nothing in the model
  is nearer within a few pixels (`EDGE_R`), and (b) that photo's own LiDAR depth agrees the surface was there.
  Patches are then levelled to the colour the photos agree on (`_match_colours`), gaps between patches are
  filled (`_fill_gaps`), and all sharp photos are used (500 at High) instead of 200.
- **Thin sheets hanging off the edges of people and furniture:** depth pixels on outlines are dropped before
  fusing (`capture.depth_edges`). On Space 4 these sheets were most of the 25 % of triangles no photo could see.
- **Studio remembers transfers** across restarts (`~/Scanvas Studio/transfers.json`), and processing a received
  scan again by hand still reaches the phone's "Get processed model".
- **Pull requests are built and tested** by both workflows without publishing a release.
- **Studio texturing failed on real scans** with "UVAtlasPartition: Non-manifold mesh". Decimating a 9M-triangle
  mesh left vertices where separate sheets touch. Fixed with `make_manifold` (removes non-manifold edges and
  vertices), a single-partition UVAtlas fallback, and lighter retries.
- **Studio downloads not published:** fixed with the HTTP 500 retry logic and the plotly packaging fix. An Intel
  Mac build was added.
- **Red, cyan and black patches on phone textures:** the brightness gain math had a precedence bug (`a * g >> 8`).
- **Long scans crashing at "Encoding texture 9 of 10" (918 MB):** each page stayed in memory. Pages now share one
  reused bitmap and are written with ImageIO, and keyframes are freed first. This came alongside other memory
  cuts: Float16 depth, 8 nearest anchors per keyframe, a bounded photo queue, compact adjacency, and a
  lightweight thumbnail.
- **Scans inside out when "Clean mesh" is on:** after welding, the orientation vote flipped. Scans are now always
  oriented toward the camera path.
- **Inside view could go up but not down:** replaced the buttons with a vertical lift stick.

## 9. Known issues and next steps

- **Owner checklist for the 5 December work (nothing was run on a phone):** (1) Space scan processed on the
  phone, with and without leaving the app; (2) send a raw scan to Studio by discovery and by typed IP, then
  Get processed model; (3) coverage view colours and frame rate (`coverage view:` line in Processing details);
  (4) tour: arrows round a corner, retake, delete, add stops, floors, web page on another device; (5) 360
  facing a window, floor patch; (6) measurements against a tape, `MEASURE` layer in AutoCAD, E57 in
  CloudCompare or ReCap; (7) notes and the inspection PDF; (8) View in AR scale, fly-through video;
  (9) first-run guide, Settings › Privacy policy.
- Owner actions for the store: contact email in `docs/privacy.html` and `App/Resources/privacy.html` (keep them
  identical), switch on GitHub Pages (main, /docs), rename the App Store Connect record (see `docs/app-store/listing.md`).
- Later Studio idea (not built): `GET /have/<transfer>` and write-then-rename uploads, so a retried send skips
  files Studio already has.
- Still open from the plan: iPad layout audit (H4), tapping the "is ready" notification opens the app but not the scan.
- Plan A2 checkpoint: scan one room with photo textures on and check ⋯ › Processing details. "start hold"
  should show a second or two held back at the start, and the camera refinement line should drop close to zero
  photos (it was about 40 of 507 before). If the badge stays yellow for long in plain or dim rooms, look at the
  exposure part of that line and at `CaptureStartLimits.minVertices`.
- Confirm on a real phone: "Get processed model" over Wi-Fi, and importing a 600k-triangle, 8192² model (about
  80 MB). Watch memory in the 3D viewer.
- People who move during a scan still end up as rough shapes in the mesh. Their colour no longer leaks onto
  the walls, but removing them from the geometry (masking with ARKit person segmentation at capture, or
  dropping depth that disagrees with later frames) is not done yet.
- Texture seams: where two photos meet, lines can still break by up to about a centimetre. Fewer seams
  helped; removing the rest needs photo-to-photo alignment along seams (not built).
- Studio spends about 40 % of its time lining photos up with the phone's mesh (`align_to_phone_mesh`); using
  fewer points per photo there is an easy speed-up that hasn't been tried.
- About 6 % of the surface gets no photo (hidden in every photo) and shows the blurry fused colour.
- Tour: eye height is still assumed (1.45 m). A stop on a stair landing can merge two floors.
- Studio's camera refinement can't remove slow drift around a loop. Pose-graph optimisation with loop closure is
  the next big step for long scans.
- Ultra is slow (18 min) and heavy; High is the sensible default.
- Pipes mode needs real-world testing. The user hasn't reported back on it yet.
- Ideas not yet built: USDZ output from Studio (would need `usd-core`), Windows/Intel GPU acceleration, and
  automatic AirDrop-free return for zip transfers.

## 10. Tied to the old account (move these)

| Item | What to do |
| --- | --- |
| GitHub repo `Darkdonald2/scanvas` | Transfer it to the new GitHub account (Settings › Transfer ownership), or fork it. Releases and Actions move with a transfer. Then update the two hard-coded links below. |
| Hard-coded release links | `App/Sources/Views/SettingsView.swift` and `Views/RawTransferView.swift` link to `https://github.com/Darkdonald2/scanvas/releases/tag/studio`. Change them if the repo owner or name changes. |
| GitHub Actions | Needs Actions enabled and the workflow permission `contents: write` (already in the workflow files). No secrets are used. |
| Claude GitHub access | Connect the new account at claude.ai/connect-github, install the Claude GitHub app on the repo, and attach the repo to new sessions. |
| AltStore | Uses the user's own Apple ID; nothing is stored in the repo. |
| Project files | `/mnt/project-files/scanvas/` only holds copies. Download anything wanted from it before leaving; the repo and releases have everything. |
| Project memory | Memory was off in this project, so nothing needs exporting. |
| Bundle id | `com.yourname.scanvas` is a placeholder. Change it only if signing with a paid developer account. |
