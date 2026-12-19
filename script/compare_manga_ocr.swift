import AppKit
import Foundation

@main struct CompareMangaOCR {
    static func main() async throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        var modelDirectory: URL?
        var output: URL?
        var download = false
        var providers = MangaOCRProviderID.allCases.filter { $0 != .oxr }
        var language = MangaOCRLanguage.japanese
        var image: URL?
        var fixture: URL?
        while !arguments.isEmpty {
            let option = arguments.removeFirst()
            func value() throws -> String {
                guard !arguments.isEmpty else { throw CLIError.usage }
                return arguments.removeFirst()
            }
            switch option {
            case "--model-dir": modelDirectory = URL(fileURLWithPath: try value(), isDirectory: true)
            case "--output": output = URL(fileURLWithPath: try value())
            case "--download-models": download = true
            case "--providers":
                let names = try value().split(separator: ",")
                providers = try names.map { guard let id = MangaOCRProviderID(rawValue: String($0)) else { throw CLIError.usage }; return id }
                guard !providers.isEmpty else { throw CLIError.usage }
            case "--language": guard let parsed = MangaOCRLanguage(rawValue: try value()) else { throw CLIError.usage }; language = parsed
            case "--make-fixture": fixture = URL(fileURLWithPath: try value())
            default: guard !option.hasPrefix("-"), image == nil else { throw CLIError.usage }; image = URL(fileURLWithPath: option)
            }
        }
        if let output {
            let outputPath = output.standardizedFileURL.resolvingSymlinksInPath().path
            for source in [image, fixture].compactMap({ $0 }) {
                guard source.standardizedFileURL.resolvingSymlinksInPath().path != outputPath else { throw CLIError.usage }
            }
        }
        if let fixture {
            let canvas = NSImage(size: NSSize(width: 1200, height: 900))
            canvas.lockFocus()
            NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 1200, height: 900).fill()
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 56), .foregroundColor: NSColor.black]
            ("今日はいい天気ですね。\n漫画を読んで日本語を勉強します。\n明日も一緒に頑張りましょう。" as NSString).draw(in: NSRect(x: 60, y: 180, width: 1080, height: 640), withAttributes: attributes)
            canvas.unlockFocus()
            guard let tiff = canvas.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) else { throw CLIError.usage }
            try png.write(to: fixture, options: .atomic)
            if image == nil { image = fixture }
        }
        guard let image, let output else { throw CLIError.usage }
        // Explicit downloads need an explicit destination, avoiding surprises in the user's app store.
        guard !download || modelDirectory != nil else { throw CLIError.usage }
        let resource = try image.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard resource.isRegularFile == true, let byteCount = resource.fileSize,
              byteCount > 0, byteCount <= MangaOCRProviderImage.maximumBytes else { throw MangaOCREngineError.imageUnavailable }
        let imageData = try Data(contentsOf: image, options: .mappedIfSafe)
        let store = MangaOCRModelStore(directory: modelDirectory)

        if download {
            var sets: [MangaOCRModelSet] = []
            if providers.contains(.mangaCTC) { sets.append(.mangaCTC) }
            if providers.contains(.mangaOCR) { sets.append(.mangaOCR) }
            if providers.contains(.appleVision), sets.isEmpty { sets.append(.textDetector) }
            for set in sets {
                try await store.download(set) { _ in }
            }
        }
        let engine = MangaLocalOCREngine(store: store)
        let instances: [any MangaOCRProvider] = providers.map {
            switch $0 {
            case .mangaOCR: MangaLocalOCRProvider(model: .mangaOCR, engine: engine)
            case .mangaCTC: MangaLocalOCRProvider(model: .mangaCTC, engine: engine)
            case .appleVision: MangaAppleVisionProvider(store: store, localEngine: engine)
            case .paddleVL: MangaPaddleOCRProvider()
            case .oxr: MangaOXRProvider()
            }
        }
        let report = try await MangaOCRComparisonRunner().run(data: imageData, providers: instances,
            language: language, rightToLeft: language == .japanese) { run in
                FileHandle.standardError.write(Data("\(run.providerID.rawValue): \(run.error ?? "ok") (\(run.elapsedSeconds)s)\n".utf8))
            }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: output, options: .atomic)
    }
    enum CLIError: LocalizedError {
        case usage
        var errorDescription: String? { "Usage: IMAGE --output REPORT.json [--model-dir DIR --download-models] [--providers mangaOCR,mangaCTC,appleVision,paddleVL,oxr] [--language ja|en] [--make-fixture PNG]" }
    }
}
