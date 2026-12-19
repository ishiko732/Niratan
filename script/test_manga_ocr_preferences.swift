// test-sources: Features/Manga/OCR/MangaOCRPreferences.swift
import Foundation

@main struct MangaOCRPreferencesTests {
    @MainActor static func main() throws {
        let suite = "Niratan.OCRPreferencesTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = MangaOCRPreferences(defaults: defaults)
        preferences.paddleServiceURL = "http://100.77.59.20:19086"
        precondition(MangaOCRPreferences(defaults: defaults).paddleServiceURL == "http://100.77.59.20:19086")
        precondition(preferences.processingMode == .perRegion)
        preferences.processingMode = .wholePage
        precondition(MangaOCRPreferences(defaults: defaults).processingMode == .wholePage)
        let colorRevision = preferences.selectionRevision
        precondition(preferences.outlineColorHex == "FF3B30")
        preferences.outlineColorHex = "00abef"
        precondition(preferences.outlineColorHex == "00ABEF")
        precondition(defaults.string(forKey: MangaOCRPreferences.outlineColorHexKey) == "00ABEF")
        precondition(MangaOCRPreferences(defaults: defaults).outlineColorHex == "00ABEF")
        for invalid in ["", "#00ABEF", "00ABEF80", "GGGGGG", " 123  ", "１２３４５６"] {
            preferences.outlineColorHex = invalid
            precondition(preferences.outlineColorHex == "FF3B30")
            defaults.set(invalid, forKey: MangaOCRPreferences.outlineColorHexKey)
            precondition(MangaOCRPreferences(defaults: defaults).outlineColorHex == "FF3B30")
        }
        defaults.set(123, forKey: MangaOCRPreferences.outlineColorHexKey)
        precondition(MangaOCRPreferences(defaults: defaults).outlineColorHex == "FF3B30")
        precondition(preferences.selectionRevision == colorRevision, "Outline color must not invalidate OCR")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let originalRevision = preferences.selectionRevision
        try preferences.setModelDirectory(directory)
        precondition(preferences.selectionRevision == originalRevision + 1)
        precondition(defaults.data(forKey: MangaOCRPreferences.directoryBookmarkKey) != nil)
        let restored = MangaOCRPreferences(defaults: defaults)
        let resolvedDirectory = try restored.resolveModelDirectory()
        precondition(resolvedDirectory?.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path)
        let movedDirectory = directory.appendingPathExtension("moved")
        defer { try? FileManager.default.removeItem(at: movedDirectory) }
        let resolutionRevision = restored.selectionRevision
        try FileManager.default.moveItem(at: directory, to: movedDirectory)
        let movedResolution = try restored.resolveModelDirectory()
        precondition(movedResolution?.resolvingSymlinksInPath().path == movedDirectory.resolvingSymlinksInPath().path)
        precondition(restored.modelDirectory?.resolvingSymlinksInPath().path == movedDirectory.resolvingSymlinksInPath().path)
        precondition(restored.selectionRevision == resolutionRevision, "Bookmark relocation must not invalidate a run")
        let selectedPath = restored.modelDirectory?.path
        let storedPath = defaults.string(forKey: MangaOCRPreferences.directoryPathKey)
        defaults.set(Data([0, 1, 2]), forKey: MangaOCRPreferences.directoryBookmarkKey)
        do {
            _ = try restored.resolveModelDirectory()
            fatalError("An invalid bookmark must not fall back to the default model directory")
        } catch is MangaOCRPreferencesError {}
        precondition(restored.modelDirectory?.path == selectedPath)
        precondition(defaults.string(forKey: MangaOCRPreferences.directoryPathKey) == storedPath)
        let resetRevision = restored.selectionRevision
        try restored.setModelDirectory(nil)
        precondition(restored.selectionRevision == resetRevision + 1)
        precondition(restored.modelDirectory == nil)
        precondition(defaults.data(forKey: MangaOCRPreferences.directoryBookmarkKey) == nil)
        precondition(defaults.string(forKey: MangaOCRPreferences.directoryPathKey) == nil)
        print("OCR preferences persistence and unavailable-directory tests passed")
    }
}
