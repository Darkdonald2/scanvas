import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// "Web tour (zip)" (plan B3): a folder that opens in any browser, zipped.
///
///     <Tour name>/index.html    the viewer (App/Resources/TourViewer.html) with the tour written into it
///     <Tour name>/tour.json     the same data, for anyone who wants it (the page does not read it)
///     <Tour name>/stops/NN.jpg  each stitched stop's panorama, at most 4096 px wide, JPEG quality 0.8
///
/// The data goes into the page instead of being fetched, because browsers refuse fetch() of local files.
/// Links are the ones the app shows (`Tour.links(of:)`); stops that are not stitched are left out, and so are
/// links to them. Conventions (headings, `rotation`, eye height) are described at the top of TourViewer.html and
/// checked by Tests/TourViewer/run.js. Runs on the export's background thread.
enum TourWebExport {
    /// Replaced by the tour's JSON; appears exactly once in TourViewer.html.
    static let marker = "/*TOUR_DATA*/null"
    static let maxWidth = 4096
    static let quality: Double = 0.8
    /// The viewer's assumed eye height above the floor (the same as `PanoSceneController.eyeHeight`).
    static let eyeHeight: Float = 1.45

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    private struct WebStop: Encodable {
        var id: Int
        var image: String
        var position: [Float]
        var rotation: Float
        /// Indices into `stops` of this file (not stop ids).
        var links: [Int]
        /// Plan B4: 0 is the lowest floor (`TourGraph.floors`, over the stops in this file).
        var floor: Int
    }

    private struct WebTour: Encodable {
        var name: String
        var eyeHeight: Float
        var stops: [WebStop]
        /// Walked paths seen from above, [[x, z]] per leg.
        var paths: [[[Float]]]
        /// The floors of each path's two ends, [from, to] (same order as `paths`).
        var pathFloors: [[Int]]
    }

    static func export(name: String, folder: URL, outDir: URL, safeName: String,
                       progress: @escaping (String) -> Void) throws -> URL {
        guard let tour = Tour.load(folder) else { throw Failure(message: String(localized: "The tour file couldn't be read.")) }
        guard let templateURL = Bundle.main.url(forResource: "TourViewer", withExtension: "html"),
              let template = try? String(contentsOf: templateURL, encoding: .utf8),
              template.components(separatedBy: marker).count == 2 else {
            throw Failure(message: String(localized: "The web viewer is missing from the app."))
        }
        let fm = FileManager.default
        let site = outDir.appendingPathComponent(safeName, isDirectory: true)
        try? fm.removeItem(at: site)
        try fm.createDirectory(at: site.appendingPathComponent("stops", isDirectory: true), withIntermediateDirectories: true)

        // The panoramas. A stitched stop whose picture can't be read is left out like an unstitched one.
        let stitched: [Int] = tour.stops.indices.filter { tour.stops[$0].stitched }
        var kept: [Int] = []
        var files: [Int: String] = [:]
        for (n, i) in stitched.enumerated() {
            let stop = tour.stops[i]
            progress(String(localized: "Preparing stop \(n + 1) of \(stitched.count)…"))
            let source = folder.appendingPathComponent(stop.folderName, isDirectory: true)
                .appendingPathComponent(TourStop.panoramaName)
            let file = String(format: "stops/%02d.jpg", stop.id)
            let target = site.appendingPathComponent(file)
            let ok: Bool = autoreleasepool { reencode(source, to: target) }
            if ok {
                kept.append(i)
                files[i] = file
            }
        }
        guard !kept.isEmpty else {
            try? fm.removeItem(at: site)
            throw Failure(message: String(localized: "None of this tour's stops has been stitched yet. Stitch them first (⋯ › Stitch missing stops)."))
        }

        var newIndex: [Int: Int] = [:]
        for (k, i) in kept.enumerated() { newIndex[i] = k }
        // Floors of the stops in the page (the same rule and setting as the app's map).
        let heights: [Float] = kept.map { tour.stops[$0].point.y }
        let floors: [Int] = Tour.floorsOn ? TourGraph.floors(heights: heights) : [Int](repeating: 0, count: kept.count)
        var stops: [WebStop] = []
        for (k, i) in kept.enumerated() {
            let stop = tour.stops[i]
            let links: [Int] = tour.links(of: i).compactMap { newIndex[$0] }
            stops.append(WebStop(id: stop.id, image: files[i] ?? "", position: stop.position,
                                 rotation: stop.rotation, links: links, floor: floors[k]))
        }
        let paths: [[[Float]]] = tour.mapPaths().map { line in line.map { [$0.x, $0.y] } }
        let ends: [SIMD2<Int>] = Tour.pathFloors(legs: tour.legs ?? [], heights: heights, floors: floors)
        let pathFloors: [[Int]] = ends.map { [$0.x, $0.y] }
        let web = WebTour(name: name, eyeHeight: eyeHeight, stops: stops, paths: paths, pathFloors: pathFloors)

        // JSONEncoder writes "/" as "\/", so a name containing "</script>" cannot end the page's script early.
        let data = try JSONEncoder().encode(web)
        guard let json = String(data: data, encoding: .utf8) else { throw Failure(message: String(localized: "The tour couldn't be written.")) }
        let html = template.replacingOccurrences(of: marker, with: json)
        try html.write(to: site.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try data.write(to: site.appendingPathComponent("tour.json"), options: .atomic)

        progress(String(localized: "Zipping…"))
        let zip = outDir.appendingPathComponent(safeName + ExportFormat.tourWeb.suffix + ".zip")
        try? fm.removeItem(at: zip)
        try Exporter.zipFolder(site, to: zip)
        try? fm.removeItem(at: site)
        return zip
    }

    /// Writes `source` as a JPEG at most `maxWidth` wide (never enlarged). False when it can't be read or written.
    static func reencode(_ source: URL, to target: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil) else { return false }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? Int) ?? maxWidth
        let height = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let longest = max(width, height)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceThumbnailMaxPixelSize: min(maxWidth, longest),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return false }
        guard let dest = CGImageDestinationCreateWithURL(target as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return false
        }
        let props2: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, props2 as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }
}
