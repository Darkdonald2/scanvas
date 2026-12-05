"""The app's own views and helpers whose text parameter is a LocalizedStringKey (plan E4), so a literal passed to
them is looked up in Localizable like Text("…"). (file suffix, function or type name, argument label or index)."""
LSK_CUSTOM = {
    ("Views/HomeView.swift", "ModeTile", "title"),
    ("Views/HomeView.swift", "ModeTile", "subtitle"),
    ("Capture/CoverageOverlay.swift", "row", 1),
    ("Capture/FinishCheckSheet.swift", "row", 1),
}
LSK_CUSTOM |= {
    ("Capture/ObjectCapture.swift", "hint", 0),
    ("Capture/ObjectCapture.swift", "bigButton", 0),
}
LSK_CUSTOM |= {
    ("Panorama/Tour.swift", "TourFacingCard", "title"),
    ("Panorama/Tour.swift", "TourFacingCard", "detail"),
    ("Panorama/Tour.swift", "TourFacingCard", "note"),
    ("Panorama/TourRetake.swift", "TourFacingCard", "title"),
    ("Panorama/TourRetake.swift", "TourFacingCard", "detail"),
    ("Panorama/TourRetake.swift", "TourFacingCard", "note"),
}
LSK_CUSTOM |= {
    ("Views/WelcomeGuide.swift", "guidePage", "title"),
    ("Views/WelcomeGuide.swift", "row", "title"),
    ("Views/WelcomeGuide.swift", "row", "text"),
    ("Views/WelcomeGuide.swift", "GuideMode", "title"),
    ("Views/WelcomeGuide.swift", "GuideMode", "line"),
}

# Texts looked up at run time by their English value (NSLocalizedString(value) / LocalizedStringKey(value)), because
# the value itself stays English in the model: it is also written into exports or project files. Each must still be
# a literal in the named file (checked by extract.py), except where marked derived. (file suffix, text, derived)
DYNAMIC_KEYS = [
    # PipeSystem.presets names, shown in the run menus (PipeSurveyView, PipeDetailView); PipeExport keeps English.
    ("Models/PipeSurvey.swift", "Waste pipe", False), ("Models/PipeSurvey.swift", "Soil pipe", False),
    ("Models/PipeSurvey.swift", "Rainwater pipe", False), ("Models/PipeSurvey.swift", "Floor drain line", False),
    ("Models/PipeSurvey.swift", "Condensate drain", False), ("Models/PipeSurvey.swift", "Vent pipe", False),
    ("Models/PipeSurvey.swift", "Storm water", False), ("Models/PipeSurvey.swift", "Foul water", False),
    # PipePoint.Kind titles (fitting menus); PipeExport writes them into CSV/IFC/PDF in English.
    ("Models/PipeSurvey.swift", "Point", False), ("Models/PipeSurvey.swift", "45° bend", False),
    ("Models/PipeSurvey.swift", "90° bend", False), ("Models/PipeSurvey.swift", "45° Y junction", False),
    ("Models/PipeSurvey.swift", "Tee", False), ("Models/PipeSurvey.swift", "Cleanout", False),
    ("Models/PipeSurvey.swift", "Riser / stack", False), ("Models/PipeSurvey.swift", "Drop / opening", False),
    ("Models/PipeSurvey.swift", "Floor drain", False), ("Models/PipeSurvey.swift", "Gully", False),
    ("Models/PipeSurvey.swift", "Trap", False), ("Models/PipeSurvey.swift", "Manhole", False),
    ("Models/PipeSurvey.swift", "Outlet", False), ("Models/PipeSurvey.swift", "Reducer", False),
    # NoteSeverity titles (NotesUI); the inspection report keeps English.
    ("Models/PinnedNote.swift", "Info", False), ("Models/PinnedNote.swift", "Minor", False),
    ("Models/PinnedNote.swift", "Major", False),
    # Segmented pickers showing an enum's raw value.
    ("Views/ProjectDetailView.swift", "3D", False), ("Views/ProjectDetailView.swift", "Plan", False),
    ("Views/ProjectDetailView.swift", "Colour", False), ("Views/ProjectDetailView.swift", "Surfaces", False),
    ("Views/ProjectDetailView.swift", "Wireframe", False),
    ("Views/PipeDetailView.swift", "Photos", False), ("Views/PipeDetailView.swift", "Data", False),
    ("Views/SceneViewer.swift", "Inside", False), ("Views/SceneViewer.swift", "Outside", False),
    ("Export/FlyThroughPath.swift", "Landscape 16:9", False), ("Export/FlyThroughPath.swift", "Portrait 9:16", False),
    # CADUnit.title is rawValue.capitalized.
    ("Util/Units.swift", "Millimetres", True), ("Util/Units.swift", "Centimetres", True),
    ("Util/Units.swift", "Metres", True), ("Util/Units.swift", "Inches", True), ("Util/Units.swift", "Feet", True),
    # Quantities notes (QuantitiesUI); the CSV export keeps English.
    ("Process/Quantities.swift", "From the wall centre lines (the room plan has no floor outline)", False),
    ("Process/Quantities.swift", "The room plan has no floor or walls", False),
    ("Process/Quantities.swift", "The room plan has no floor outline and the walls do not form a closed loop", False),
    ("Process/Quantities.swift", "the scan has openings", False),
    ("Process/Quantities.swift", "the scan has no surface", False),
    ("Process/Quantities.swift", "the surface's faces point different ways", False),
]
