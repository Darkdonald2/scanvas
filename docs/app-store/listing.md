# Scanvas: App Store listing material (version 1.1.0)

Drafts for App Store Connect. Nothing here has been submitted; submitting is the owner's action. Character limits
are App Store Connect's; every text below was counted and is inside its limit (counts in brackets).

## 1. Name: listing name and display name

There are two different names:

- **Listing name** (App Store Connect › App Information › Name, up to 30 characters): the name shown on the App
  Store page and in search. The app record is currently named **"lidarlab"**. It can be changed in App Store
  Connect while a version is being prepared (it must be unique on the App Store).
- **Display name** (`CFBundleDisplayName` in `project.yml`, currently **"Scanvas"**): the name under the icon on the
  home screen. It comes from the app build, not from App Store Connect.

App Review expects the two to match closely; a store page called "lidarlab" for an app that shows "Scanvas" on the
home screen can be questioned under the accurate-metadata rules. Recommendation: rename the listing so it starts
with "Scanvas" (the display name stays "Scanvas"). Three options (name and subtitle each up to 30 characters):

| Option | Name | Subtitle |
| --- | --- | --- |
| A (recommended) | Scanvas: LiDAR 3D Scanner (25) | Floor plans, 3D models, 360s (28) |
| B | Scanvas 3D Scanner (18) | Rooms, spaces, pipes and tours (30) |
| C | Scanvas – Scan to CAD (21) | LiDAR scans to DXF, IFC, OBJ (28) |

If "Scanvas" alone is free on the store, it can be the name and the subtitle carries the description.

## 2. Promotional text (up to 170; can be changed at any time without a new version)

> Scan rooms into floor plans, spaces into textured 3D models, and walk-through 360° tours. Export DXF, IFC, OBJ,
> PDF and more. Free, with no account. (148)

## 3. Description (up to 4000)

```
Scanvas turns your iPhone or iPad into a measuring and scanning tool for rooms, buildings and sites. Everything is free: unlimited scans and every export format, with no account and no subscription.

SCAN MODES
• Room: a floor plan with walls, doors, windows and furniture, using Apple's RoomPlan.
• Space: any area as a 3D mesh wrapped in photos taken while you scan. Coverage colours show what is well photographed, and warnings tell you to slow down or move closer.
• Object: guided capture around an object for a textured 3D model.
• Photos: build a 3D model from photos you already took.
• Pipes: trace drainage runs and record lengths, falls, levels, fittings and photos.
• Measure: tap to measure distances in AR.
• 360 Photo: guided photos stitched into a 360° panorama.
• Tour: linked 360° photos you can walk through, room to room and floor to floor.

MEASURE AND EXPORT
• Saved measurements, floor and wall areas, ceiling height and room volume.
• Floor plans as DXF (AutoCAD, Revit), IFC (Revit, ArchiCAD), PDF and PNG.
• 3D models as OBJ, GLB, USDZ, STL, PLY and 3D DXF; point clouds as PTS and XYZ.
• Pipe surveys as a PDF report, DXF drawing, IFC, CSV schedule and plan image.
• Tours as a self-contained web page you can share.
• Fly-through videos of tours and 3D scans, and View in AR to see a model at real size.

ORGANISED
Folders, search, notes and the place of each scan, all on your device.

SCANVAS STUDIO (OPTIONAL)
Scanvas Studio is a free companion app for Mac and Windows. If you want denser, sharper models from long Space scans, send the raw scan from your phone to Studio over your own Wi-Fi and bring the finished model back. You do not need Studio to use Scanvas: every mode and export works on the phone alone.

DEVICE REQUIREMENTS
Room, Space, Pipes, Object and Photos need the LiDAR sensor of an iPhone Pro (12 Pro or newer) or an iPad Pro. On other devices those modes are shown but cannot be started; 360 Photo, Tour and Measure work on any iPhone or iPad that runs iOS 17.

PRIVACY
Scans, photos and notes stay on your device. Scanvas has no account, no analytics, no advertising and no tracking. A scan leaves the device only when you send it to your own computer or share it yourself.
```

(Length: see the check at the end of this file.)

## 4. Keywords (up to 100 characters, comma separated, no spaces after commas)

```
lidar,3d scanner,floor plan,room scan,dxf,ifc,point cloud,mesh,360,virtual tour,measure,survey,pipe
```

Words already in the name and subtitle are indexed anyway, so they are not repeated here. Adjust after choosing the
name option (for example drop "floor plan" if it is in the subtitle and add "cad" or "bim").

## 5. What's new in 1.1.0 (up to 4000)

```
A big update:
• Space scans: warnings when you move too fast or stand too close or far, a steadier start, a coverage view that shows what is well photographed, a check before you finish, and small holes filled.
• Tours: arrows follow the way you walked, retake or delete a stop, add stops later, multiple floors, and share a tour as a web page.
• 360 photos: bright windows keep their view, a cleaner floor patch, and more sharing sizes.
• Measurements: save measurements, floor and wall areas, ceiling height and room volume, with CSV and DXF export.
• Library: folders, search, notes and place for each scan.
• Fly-through videos of tours and Space or Room scans, and View in AR (Quick Look) for Object, Room and Space scans.
• Low light: a torch switch when it is too dark for good photos.
• Space processing carries on in the background when iOS allows it, can be continued if it was interrupted, and can notify you when a scan is ready.
• A short guide on first launch, and a privacy policy in Settings.
• On devices without LiDAR, the modes that need it are shown with a short explanation.
```

Before submitting, remove any line whose feature is not in the build being submitted, and add lines for packages
merged after this was written (for example pinned notes and the inspection report).

## 6. URLs

- **Privacy Policy URL (required):** `https://darkdonald2.github.io/scanvas/privacy.html`. It works only after GitHub
  Pages is switched on: repository Settings › Pages › Build and deployment › Deploy from a branch › `main`, folder
  `/docs`. Open the address in a browser to check before submitting. The policy's contact line is a placeholder
  (`[contact email to be added by the owner]`) that must be filled in first (in both `docs/privacy.html` and
  `App/Resources/privacy.html`, which CI keeps identical).
- **Support URL (required):** `[support URL to be added by the owner]` (for example a GitHub Pages page with a contact
  address, or the repository's Issues page if the repository is public).
- **Marketing URL (optional):** `[marketing URL to be added by the owner, or leave empty]`.

## 7. App Privacy questionnaire (App Store Connect › App Privacy)

Answer: **"No, we do not collect data from this app."** Result on the store page: **Data Not Collected.**

Why, from the code (review of `App/Sources` for this release):

- No analytics, crash-reporting, advertising or other third-party SDKs: `project.yml` has no package dependencies,
  and the sources import only Apple frameworks.
- No server of the developer's: the only network code is `Views/RawTransferView.swift`, which finds Scanvas Studio on
  the local network with Bonjour (`_scanvas._tcp`) and talks plain HTTP to it (`/hello`, `/upload`, `/done`,
  `/result`). Studio runs on the user's own computer and makes no outbound requests either. Apple's definition of
  "collect" is data transmitted off the device in a way the developer or a third party can access; data the user
  sends to their own computer is not that.
- No location (no Core Location; the "place" of a scan is typed text), no contacts, no microphone, no advertising
  identifier, no tracking. Nothing is uploaded anywhere else.
- The two GitHub links in the app (download Studio, privacy policy online) open in Safari.

If a later version adds analytics, crash reporting, accounts or cloud sync, these answers must be revisited.

## 8. Export compliance (encryption)

`project.yml` sets `ITSAppUsesNonExemptEncryption: false`, so App Store Connect does not ask the question for each
build. This is correct: the app contains no encryption of its own (no CryptoKit, CommonCrypto or other crypto
library in `App/Sources`), and its only networking is the system's `URLSession` (plain HTTP to the user's own
computer) and `Network.framework`'s Bonjour browser. Use of encryption built into iOS through standard system
networking is exempt. If asked manually: "Does your app use encryption?" **No** (or, if the form asks about exempt
encryption: only encryption provided by the operating system).

## 9. Age rating questionnaire

Answer **None / No** to every item: no violence, horror, mature or suggestive themes, profanity, alcohol, tobacco or
drugs, gambling, contests, medical information, unrestricted web access (the app has no web browser; links open
Safari), user-generated content shared with others, messaging or chat, advertising, or in-app purchases. Expected
rating: **4+**. Apple revised the questionnaire in 2025 (new 13+, 16+ and 18+ ratings and extra questions about
in-app controls and capabilities): answer the new items the same way (the app has none of those capabilities) and
check the computed rating before saving.

## 10. Notes for App Review

```
Scanvas is a LiDAR scanning and measuring app. No account or sign-in is needed, and there are no in-app purchases.

Device: Room, Space, Pipes, Object and Photos need a LiDAR sensor (iPhone 12 Pro or newer Pro models, or iPad Pro). On a device without LiDAR those tiles are dimmed with an explanation, and 360 Photo, Tour and Measure work normally. To review the main features, please use a LiDAR iPhone or iPad Pro if possible.

Quick test (about two minutes): tap Room, scan part of a room, tap "Done with this room", then "Save scan"; open the scan and use Export › Floor plan · PDF. Or tap 360 Photo and follow the dots.

Scanvas Studio is optional. It is a free companion app the user runs on their own Mac or Windows PC to build denser models from raw scans. "Send to computer" (in the ⋯ menu of a Space or Pipes scan made with Settings › Computer processing › Raw capture on) finds Studio on the same Wi-Fi with Bonjour and sends the scan directly to it over the local network, protected by a pairing code shown in Studio. Nothing is sent to us or to any other server, and the app works fully without Studio. This is why the app asks for Local Network access, and only when that screen is opened. A screen recording of the transfer is attached.
```

**Screen recording script (about 30 seconds, record with the iPhone's Screen Recording and attach it in App Review
Information › Attachment):**

1. (0–5 s) Scanvas Studio open on the computer, showing "Waiting for scans at …" and the pairing code (film the
   computer screen with a second device, or start with a computer screenshot; the iPhone recording itself shows
   only the phone).
2. (5–10 s) On the phone: Home › a Space scan made with Raw capture on (Settings › Computer processing) › ⋯ › Send to computer.
3. (10–15 s) The local network permission prompt if it appears (tap Allow), then the computer appears under
   "Send over Wi-Fi". Type the pairing code, tap "Send to <computer>".
4. (15–22 s) The progress bar fills; "Sent. Scanvas Studio is processing it now."
5. (22–30 s) Skip ahead (cut) to when Studio has finished: "Get processed model" › "Imported … triangles", close the
   screen, and the scan shows the new model.

## 11. Other App Store Connect fields

- **Category:** Primary *Productivity* or *Utilities*; secondary *Graphics & Design* (owner's choice).
- **Price:** Free. **In-app purchases:** none.
- **Required device capabilities:** none are set (`UIRequiredDeviceCapabilities` is not in `project.yml`), so the
  app installs on any iPhone or iPad with iOS 17. That is why non-LiDAR devices get the dimmed tiles; do not add
  `lidar` requirements unless the owner decides to limit the app to LiDAR devices (that cannot be undone for
  people who already installed it on other devices).
- **Copyright:** `[year and owner name, to be added by the owner]`.

## Length check

Counted with a script when this file was written: promotional text 148 / 170, description 2,225 / 4000, what's new 1095 /
4000, keywords 99 / 100, each name ≤ 30 and each subtitle ≤ 30. Recount after any edit.
