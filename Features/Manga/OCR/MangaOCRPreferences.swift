import Foundation
import CoreGraphics
import Observation

nonisolated enum MangaOCRProcessingMode: String, CaseIterable, Codable, Sendable {
    case perRegion, wholePage
}

nonisolated enum MangaOCRPreferencesError: LocalizedError {
    case modelDirectoryUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .modelDirectoryUnavailable(let path):
            String(localized: "The selected OCR model directory is unavailable: \(path). Reconnect the drive or choose the directory again.")
        }
    }
}

@MainActor @Observable
final class MangaOCRPreferences {
    static let shared = MangaOCRPreferences()
    static let directoryPathKey = "mangaOCRModelDirectoryPath"
    static let directoryBookmarkKey = "mangaOCRModelDirectoryBookmark"
    static let processingModeKey = "mangaOCRProcessingMode"
    static let outlineColorHexKey = "externalOCROutlineColorHex"
    static let defaultOutlineColorHex = "FF3B30"

    var paddleServiceURL: String {
        didSet { defaults.set(paddleServiceURL, forKey: "paddleOCRServiceURL") }
    }
    var oxrServiceURL: String {
        didSet { defaults.set(oxrServiceURL, forKey: MangaOXRSettings.defaultsKey) }
    }
    private(set) var oxrCredentialRevision = 0
    func oxrCredentialDidChange() { oxrCredentialRevision &+= 1 }

    private var storedOutlineColorHex: String
    var outlineColorHex: String {
        get { storedOutlineColorHex }
        set {
            storedOutlineColorHex = Self.validatedOutlineColorHex(newValue)
            defaults.set(storedOutlineColorHex, forKey: Self.outlineColorHexKey)
        }
    }

    var processingMode: MangaOCRProcessingMode {
        didSet { defaults.set(processingMode.rawValue, forKey: Self.processingModeKey) }
    }
    private(set) var modelDirectory: URL?
    private(set) var selectionRevision = 0
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        paddleServiceURL = defaults.string(forKey: "paddleOCRServiceURL") ?? "http://127.0.0.1:19086"
        oxrServiceURL = defaults.string(forKey: MangaOXRSettings.defaultsKey) ?? MangaOXRSettings.defaultServiceURL
        storedOutlineColorHex = Self.validatedOutlineColorHex(defaults.string(forKey: Self.outlineColorHexKey) ?? Self.defaultOutlineColorHex)
        processingMode = defaults.string(forKey: Self.processingModeKey)
            .flatMap(MangaOCRProcessingMode.init(rawValue:)) ?? .perRegion
        modelDirectory = defaults.string(forKey: Self.directoryPathKey)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private static func validatedOutlineColorHex(_ value: String) -> String {
        guard value.utf8.count == 6,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            return defaultOutlineColorHex
        }
        return value.uppercased()
    }

    func setModelDirectory(_ directory: URL?) throws {
        guard let directory else {
            defaults.removeObject(forKey: Self.directoryBookmarkKey)
            defaults.removeObject(forKey: Self.directoryPathKey)
            modelDirectory = nil
            selectionRevision &+= 1
            return
        }
        try saveModelDirectory(directory)
        selectionRevision &+= 1
    }

    private func saveModelDirectory(_ directory: URL) throws {
        let url = directory.standardizedFileURL
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: Self.directoryBookmarkKey)
        defaults.set(url.path, forKey: Self.directoryPathKey)
        modelDirectory = url
    }

    /// A missing drive never resets the user's choice to the default model store.
    func resolveModelDirectory() throws -> URL? {
        guard let directory = modelDirectory else { return nil }
        guard let bookmark = defaults.data(forKey: Self.directoryBookmarkKey) else {
            throw MangaOCRPreferencesError.modelDirectoryUnavailable(directory.path)
        }
        do {
            var stale = false
            let resolved = try URL(resolvingBookmarkData: bookmark,
                options: [.withSecurityScope, .withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &stale)
            let scoped = resolved.startAccessingSecurityScopedResource()
            defer { if scoped { resolved.stopAccessingSecurityScopedResource() } }
            guard (try? resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                throw MangaOCRPreferencesError.modelDirectoryUnavailable(directory.path)
            }
            if stale { try saveModelDirectory(resolved) }
            modelDirectory = resolved
            return resolved
        } catch {
            throw MangaOCRPreferencesError.modelDirectoryUnavailable(directory.path)
        }
    }
}

/// Window settings only; screenshots and recognized text remain memory-only.
@MainActor
final class ExternalOCRWindowPreferences {
    nonisolated struct Settings: Codable, Equatable {
        let provider: String
        let mode: MangaOCRProcessingMode
        let autoFollow: Bool
        let region: CGRect?
    }
    static let providerKey = "externalOCRProvider"
    static let windowsKey = "externalOCRWindowPreferences"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var lastProvider: String {
        get { defaults.string(forKey: Self.providerKey) ?? "appleVision" }
        set { defaults.set(newValue, forKey: Self.providerKey) }
    }

    static func key(application: String?, title: String) -> String? {
        guard let application, !application.isEmpty,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = try? JSONEncoder().encode([application, title]) else { return nil }
        return data.base64EncodedString()
    }

    func settings(for key: String?) -> Settings? {
        guard let key, let data = (defaults.dictionary(forKey: Self.windowsKey)?[key] as? Data),
              let settings = try? JSONDecoder().decode(Settings.self, from: data),
              Self.isValid(region: settings.region) else { return nil }
        return settings
    }

    func save(_ settings: Settings, for key: String?) {
        guard let key, Self.isValid(region: settings.region),
              let data = try? JSONEncoder().encode(settings) else { return }
        var entries = defaults.dictionary(forKey: Self.windowsKey) ?? [:]
        entries[key] = data
        defaults.set(entries, forKey: Self.windowsKey)
    }

    static func isValid(region: CGRect?) -> Bool {
        guard let region else { return true }
        return [region.origin.x, region.origin.y, region.width, region.height].allSatisfy(\.isFinite)
            && region.minX >= 0 && region.minY >= 0 && region.width > 0 && region.height > 0
            && region.maxX <= 1 && region.maxY <= 1
    }
}
