"""Interpolations whose type extract.py cannot find by itself, resolved by reading the code (plan E4).
(file suffix, interpolated expression) -> format specifier."""
MANUAL = {
    ("Capture/MeshScanView.swift", "ByteCountFormatter.string(fromByteCount: scanner.rawBytes, countStyle: .file)"): "%@",
    ("Capture/ObjectCapture.swift", "model.shots"): "%lld",                 # @Published var shots = 0
    ("Capture/ObjectCapture.swift", "error.localizedDescription"): "%@",
    ("Capture/PipeSurveyView.swift", "p.code"): "%@",                       # PipeSystem.code: String
    ("Capture/PipeSurveyView.swift", "p.name"): "%@",
    ("Capture/PipeSurveyView.swift", "r.name"): "%@",                       # PipeRun.name: String
    ("Capture/PipeSurveyView.swift", "tracer.run.name"): "%@",
    ("Panorama/PanoramaViewer.swift", "full"): "%lld",                      # let full = ... Int(...) ?? 0
    ("Panorama/PanoramaViewer.swift", "full / 2"): "%lld",
    ("Panorama/PanoramaViewer.swift", "width"): "%lld",                     # ForEach([4096, 2048])
    ("Panorama/PanoramaViewer.swift", "width / 2"): "%lld",
    ("Panorama/Tour.swift", "k + 1"): "%lld",                               # floor index Int
    ("Panorama/Tour.swift", "shown + 1"): "%lld",                           # var shown: Int
    ("Panorama/Tour.swift", "item.offset + 1"): "%lld",                     # enumerated() offset
    ("Panorama/Tour.swift", "nav.current + 1"): "%lld",                     # current stop index Int
    ("Views/CompareUI.swift", "model.second.name"): "%@",                   # ScanProject.name: String
    ("Views/CompareUI.swift", "model.first.name"): "%@",
    ("Views/CompareUI.swift", "rmsText"): "%@",                             # let rmsText = units.length(...)
    ("Views/CompareUI.swift", "i + 1"): "%lld",
    ("Views/FlyThroughUI.swift", "index + 1"): "%lld",                      # enumerated() offset
    ("Views/PipeDetailView.swift", "i + 1"): "%lld",
    ("Views/PipeDetailView.swift", "j + 1"): "%lld",
    ("Views/PipeDetailView.swift", "run.name"): "%@",
    ("Views/PipeDetailView.swift", "bad"): "%lld",                          # let bad = ....count
    ("Views/PipeDetailView.swift", "index + 1"): "%lld",
    ("Views/QuantitiesUI.swift", "i + 1"): "%lld",
    ("Views/RawTransferView.swift", "computer.name"): "%@",                 # StudioComputer.name: String
    ("Views/StudioSendBanner.swift", "computer"): "%@",                     # case offer(computer: String)
}
MANUAL.update({
    ("Capture/FinishCheckSheet.swift", "p.good"): "%lld",                 # CoverageShares.percentages: Int triple
    ("Capture/FinishCheckSheet.swift", "p.weak"): "%lld",
    ("Capture/FinishCheckSheet.swift", "p.none"): "%lld",
    ("Capture/PipeTracer.swift", "run.name"): "%@",                       # PipeRun.name: String
    ("Capture/PipeTracer.swift", "w"): "%lld",                            # CVPixelBufferGetWidth: Int
    ("Capture/PipeTracer.swift", "h"): "%lld",
    ("Export/Exporter.swift", "ExportFormat.inspectionPDF.title"): "%@",
    ("Export/Exporter.swift", "format.title"): "%@",
    ("Export/PipeExport.swift", "format.title"): "%@",
    ("Export/FlyThroughVideo.swift", "s"): "%@",                          # case writer(String)
    ("Export/FlyThroughVideo.swift", "f.stop + 1"): "%lld",               # Frame.stop: Int
    ("Export/FlyThroughVideo.swift", "f.stop + 2"): "%lld",
    ("Panorama/Tour.swift", "$0 + 1"): "%lld",                            # stopActions / deleteStop: Int?
    ("Process/BackgroundProcessing.swift", "name"): "%@",                 # scanReady(_ name: String)
    ("Process/StudioAutoSend.swift", "computer.name"): "%@",              # StudioComputer.name: String
    ("Process/StudioTransfer.swift", "typed"): "%@",                      # let typed = computer.host (String)
    ("Process/StudioTransfer.swift", "p.file"): "%lld",                   # Progress.file: Int
    ("Process/StudioTransfer.swift", "p.files"): "%lld",
    ("Views/CompareUI.swift", "current.name"): "%@",
    ("Views/CompareUI.swift", "CompareText.explanation"): "%@",
    ("Views/ProjectDetailView.swift", "Self.leaveText"): "%@",
    ("Views/QuantitiesUI.swift", "w.openingCount"): "%lld",               # Wall.openingCount: Int
    ("Views/RawTransferView.swift", "link.computer"): "%@",               # StudioLink.computer: String
})
