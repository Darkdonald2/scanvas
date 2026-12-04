# Scanvas: screenshots to capture for the App Store

Screenshots must come from the app itself (App Review rejects mock-ups that don't show the real app). Take them on
your own iPhone (side button + volume up) with real scans, in this order; App Store Connect shows them in the order
you upload them, and the first two or three are the ones people see in search results.

## Sizes (check again in App Store Connect when you submit: Apple changes these)

As of December 2026, App Store Connect's screenshot specifications list, in portrait:

| Group in App Store Connect | Pixel sizes accepted | Taken on |
| --- | --- | --- |
| iPhone 6.9" | 1320 × 2868, 1290 × 2796, 1260 × 2736 | 1320: iPhone 16/17 Pro Max; 1290: 14 Pro Max, 15 Plus/Pro Max, 16 Plus |
| iPhone 6.5" | 1284 × 2778, 1242 × 2688 | 1284: iPhone 12/13 Pro Max, 14 Plus; 1242: XS Max, 11 Pro Max |
| iPhone 6.3" | 1206 × 2622, 1179 × 2556 | 1206: iPhone 16/17 Pro; 1179: 14 Pro, 15, 15 Pro, 16 |
| iPad 13" | 2064 × 2752, 2048 × 2732 | iPad Pro 13" (M4), iPad Pro 12.9" |

- An iPhone screenshot is already at its phone's native size, so take them on the phone and upload as they are
  (PNG or JPEG, no transparency, no frames). App Store Connect asks for at least one set for the largest iPhone size
  it requires and scales it down for smaller phones; which iPhone group is mandatory has changed over the years, so
  look at the "iPhone" media section when you submit and fill the one marked required. If your phone's size is not
  the required one, borrow a phone of that size or use the same screens on the Xcode Simulator only for screens that
  don't need the camera (Home, Settings, a saved model): camera screens must come from a real device.
- 1 to 10 screenshots per size. Aim for 6 to 8.
- **iPad:** the app runs on iPad (`TARGETED_DEVICE_FAMILY` is 1,2), so a 13" iPad set is required. Take it on an
  iPad Pro, or ask a friend with one. Without any iPad, the only alternative is to make the app iPhone-only, which is
  a separate decision (and stops it being offered to iPad users).
- Optional: an App Preview video (15–30 s) per size; not needed for a first submission.

## Before you start

- Use a clean, well lit, tidy room with some furniture and a door and window.
- Status bar: full battery icon is nicer; turn on Do Not Disturb so no notifications appear.
- Name the scans sensibly ("Living room", "Office, 2nd floor"), since names show on screen.
- Light mode or dark mode does not matter: the app is always dark.
- Do not show personal information (addresses in notes, faces, family photos on the walls, documents).

## The screenshots, in order

1. **Home screen with your scans.** The mode tiles at the top and, below them, "Your scans" with 4–6 scans that have
   thumbnails (a room plan, a textured Space scan, a 360 photo, a tour). Scroll so the first row of tiles and the
   first scans are both visible. Message: "Scan rooms, spaces, objects, pipes and 360s".
2. **Room scan in progress.** Room mode while RoomPlan is drawing the walls, doors and the 3D outline over the
   camera view, about half the room done. Message: "Floor plans as you walk".
3. **Finished floor plan.** Open the Room scan and show its plan view with dimensions (the 2D plan, not the 3D
   view). Message: "Walls, doors, windows, dimensions".
4. **Textured Space scan in the 3D viewer.** A Space scan of a room or facade with photo textures, turned to an
   angle that shows depth (dollhouse-like view if available). Message: "Photo-textured 3D models".
5. **Export list.** The Export sheet of a scan, showing the list of formats (DXF, IFC, PDF, OBJ, GLB…). Message:
   "DXF, IFC, OBJ, PDF and more".
6. **Space scan with the coverage view.** During a Space scan, the mesh tinted green and amber with a warning or the
   status badge visible. Message: "See what is well captured".
7. **360 photo or tour.** The tour viewer inside a 360 with the arrows to the next stop and the small map, or a 360
   photo in the viewer. Message: "Walk-through 360° tours".
8. **Measurements and quantities.** A scan with saved measurements on screen, or the quantities (floor area, wall
   area, ceiling height, volume). Message: "Measure areas and volumes".
9. **Pipes (optional).** A pipe survey's plan or the tracing screen with a run and its fall. Message: "Survey
   drainage runs".
10. **Settings › Help and privacy (optional).** Shows there is no account and scans stay on the device. Usually
    better left out in favour of feature screens.

Captions ("Message" above) are optional. If you add text, put it in the image above or below the screenshot,
keep it short, and make sure it describes what the screenshot actually shows.

## iPad set

Same order, taken on the iPad. Prefer portrait for consistency. Leave out screens that do not work on the iPad
being used (for example Room and Space on an iPad without LiDAR); App Store screenshots must show features that
work on that device family.
