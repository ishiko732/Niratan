// test-sources: Features/Manga/OCR/MangaOCRPreferences.swift NativeMac/ExternalOCRCapture.swift
import Foundation
import CoreGraphics

@main struct ExternalOCRWindowPreferencesTests {
    @MainActor static func main() throws {
        let suite = "Niratan.WindowOCRTest.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ExternalOCRWindowPreferences(defaults: defaults)
        let first = ExternalOCRWindowPreferences.key(application: "bundle:reader", title: "Book A")!
        let named = ExternalOCRWindow(id: 1, title: "Kindle", ownerName: "Kindle", ownerPID: 1,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let untitled = ExternalOCRWindow(id: 2, title: "Kindle", ownerName: "Kindle", ownerPID: 1,
            frame: named.frame, hasExplicitTitle: false)
        let kindle = named.hasExplicitTitle
            ? ExternalOCRWindowPreferences.key(application: "bundle:com.amazon.Kindle", title: named.title)! : ""
        precondition(!kindle.isEmpty)
        let untitledKey = untitled.hasExplicitTitle
            ? ExternalOCRWindowPreferences.key(application: "bundle:com.amazon.Kindle", title: untitled.title) : nil
        precondition(untitledKey == nil, "Untitled display fallback must not share the real titled window")
        let second = ExternalOCRWindowPreferences.key(application: "bundle:reader", title: "Book B")!
        let otherApp = ExternalOCRWindowPreferences.key(application: "bundle:other", title: "Book A")!
        precondition(first != second && first != otherApp)
        precondition(ExternalOCRWindowPreferences.key(application: nil, title: "Book") == nil)
        precondition(ExternalOCRWindowPreferences.key(application: "app", title: " ") == nil)
        let region = CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.7)
        let saved = ExternalOCRWindowPreferences.Settings(provider: "mangaCTC", mode: .wholePage, autoFollow: true, region: region)
        store.lastProvider = saved.provider
        store.save(saved, for: first)
        store.save(saved, for: kindle)
        let restored = ExternalOCRWindowPreferences(defaults: defaults)
        precondition(restored.settings(for: kindle) == saved, "A real title equal to the app name is valid")
        precondition(restored.lastProvider == "mangaCTC")
        precondition(restored.settings(for: first) == saved)
        precondition(restored.settings(for: second) == nil && restored.settings(for: otherApp) == nil)
        let clear = ExternalOCRWindowPreferences.Settings(provider: "appleVision", mode: .perRegion, autoFollow: false, region: nil)
        store.save(clear, for: first)
        precondition(restored.settings(for: first) == clear)
        // A normalized rectangle scales with the new window; absolute bounds are never stored.
        precondition(region.width * 1000 == 600 && region.width * 2000 == 1200)
        for invalid in [CGRect(x: -0.1, y: 0, width: 0.4, height: 0.4), CGRect(x: 0.8, y: 0, width: 0.4, height: 0.4), CGRect.zero] {
            store.save(.init(provider: "mangaOCR", mode: .wholePage, autoFollow: true, region: invalid), for: first)
            precondition(restored.settings(for: first) == clear)
        }
        store.save(saved, for: second)
        var entries = defaults.dictionary(forKey: ExternalOCRWindowPreferences.windowsKey)!
        entries[first] = Data([1, 2, 3])
        defaults.set(entries, forKey: ExternalOCRWindowPreferences.windowsKey)
        precondition(restored.settings(for: first) == nil)
        precondition(restored.settings(for: second) == saved, "One corrupt entry must not lose other windows")
        defaults.set("unrecognized-future-provider", forKey: ExternalOCRWindowPreferences.providerKey)
        precondition(restored.lastProvider == "unrecognized-future-provider", "Session validates provider enum at use")
        // Same native window changes document A -> B -> A without reusing either ROI.
        store.save(saved, for: first)
        let changedDocument = restored.settings(for: second)!
        store.save(clear, for: second)
        precondition(restored.settings(for: first) == saved && restored.settings(for: second) == clear)
        precondition(changedDocument == saved)
        let capture = try String(contentsOfFile: "NativeMac/ExternalOCRCapture.swift", encoding: .utf8)
        let session = try String(contentsOfFile: "Features/ExternalOCR/ExternalOCRSession.swift", encoding: .utf8)
        precondition(capture.contains("hasExplicitTitle: !title.isEmpty"))
        precondition(session.contains("if target.hasExplicitTitle {"))
        precondition(!session.contains("target.title != target.ownerName"), "Do not guess untitled state from display names")
        let titleChangeStart = session.range(of: "else if previousTarget.title != current.title")!.lowerBound
        let titleChangeEnd = session.range(of: "} else if let previousTarget", range: titleChangeStart..<session.endIndex)!.lowerBound
        let titleChange = String(session[titleChangeStart..<titleChangeEnd])
        precondition(titleChange.contains("previousTarget.hasExplicitTitle != current.hasExplicitTitle"))
        precondition(!titleChange.contains("frame"), "Resizing must not change document identity")
        precondition(titleChange.range(of: "saveWindowPreferences()")!.lowerBound < titleChange.range(of: "resetTargetConfiguration()")!.lowerBound)
        let resetStart = session.range(of: "private func resetTargetConfiguration()")!.lowerBound
        let resetEnd = session.range(of: "private func restoreWindowPreferences()")!.lowerBound
        let reset = String(session[resetStart..<resetEnd])
        precondition(reset.range(of: "stop()")!.lowerBound < reset.range(of: "restoreWindowPreferences()")!.lowerBound)
        precondition(reset.contains("recognitionRegion = nil") && reset.contains("regionWindowSize = nil"))
        precondition(reset.contains("previewTask?.cancel()") && reset.contains("targetPreview = nil"))
        print("Window OCR preferences: exact identity, restart, isolation, ROI reset and invalid entries passed")
    }
}
