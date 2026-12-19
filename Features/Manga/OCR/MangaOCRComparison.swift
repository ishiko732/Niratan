import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum MangaOCRProviderImage {
    static let maximumBytes = 20 * 1024 * 1024
    static let maximumPixels = 40_000_000

    static func decode(_ data: Data) throws -> CGImage {
        guard !data.isEmpty, data.count <= maximumBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= maximumPixels / height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
              ] as CFDictionary),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw MangaOCREngineError.imageUnavailable }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let normalized = context.makeImage() else { throw MangaOCREngineError.imageUnavailable }
        return normalized
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw MangaOCREngineError.imageUnavailable }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), data.length <= maximumBytes
        else { throw MangaOCREngineError.imageUnavailable }
        return data as Data
    }

    /// Hash visible RGB samples, not encoder metadata or undefined padding bytes.
    static func pixelSHA256(_ image: CGImage) throws -> String {
        guard let bytes = image.dataProvider?.data else { throw MangaOCREngineError.imageUnavailable }
        let data = bytes as Data
        guard image.bitsPerPixel == 32, data.count >= image.bytesPerRow * image.height
        else { throw MangaOCREngineError.imageUnavailable }
        var hash = SHA256()
        hash.update(data: Data("sRGB8:\(image.width)x\(image.height):".utf8))
        var row = Data(capacity: image.width * 3)
        for y in 0..<image.height {
            row.removeAll(keepingCapacity: true)
            for x in 0..<image.width {
                let offset = y * image.bytesPerRow + x * 4
                row.append(contentsOf: data[offset..<(offset + 3)])
            }
            hash.update(data: row)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated struct MangaOCRComparisonRun: Codable, Sendable, Identifiable {
    let id: UUID
    let providerID: MangaOCRProviderID
    let elapsedSeconds: Double
    let output: MangaOCRProviderOutput?
    let error: String?
}

nonisolated struct MangaOCRComparisonProgress: Identifiable, Sendable {
    let id: UUID
    let providerID: MangaOCRProviderID
    let page: MangaOCRPageResult
    let completed: Int
    let total: Int
    let elapsedSeconds: Double
}

nonisolated struct MangaOCRComparisonReport: Codable, Sendable {
    let imageSHA256: String
    let imageSize: CGSize
    let language: MangaOCRLanguage
    let rightToLeft: Bool
    var runs: [MangaOCRComparisonRun]
    var processingMode: MangaOCRProcessingMode? = nil
}

nonisolated enum MangaOCRComparisonError: LocalizedError {
    case japaneseOnly
    case modelDirectoryUnavailable(String)
    var errorDescription: String? {
        switch self {
        case .japaneseOnly: String(localized: "MangaOCR and Manga CTC support Japanese only.")
        case .modelDirectoryUnavailable(let message): message
        }
    }
}

/// No book identity, user library writes, or persistent OCR cache in comparisons.
actor MangaOCRComparisonRunner {
    private var running = false

    func run(data: Data, providers: [MangaOCRProviderID], language: MangaOCRLanguage,
             rightToLeft: Bool, modelDirectory: URL? = nil, processingMode: MangaOCRProcessingMode? = nil, modelDirectoryError: String? = nil,
             onProgress: (@Sendable (MangaOCRComparisonProgress) async throws -> Void)? = nil,
             onResult: @Sendable (MangaOCRComparisonRun) async -> Void) async throws -> MangaOCRComparisonReport {
        try await run(data: data, providers: providers.map { MangaOCRProviders.provider($0, modelDirectory: modelDirectory) },
                      language: language, rightToLeft: rightToLeft, processingMode: processingMode, modelDirectoryError: modelDirectoryError, onProgress: onProgress, onResult: onResult)
    }

    func run(data: Data, providers: [any MangaOCRProvider], language: MangaOCRLanguage,
             rightToLeft: Bool, processingMode: MangaOCRProcessingMode? = nil, modelDirectoryError: String? = nil,
             onProgress: (@Sendable (MangaOCRComparisonProgress) async throws -> Void)? = nil,
             onResult: @Sendable (MangaOCRComparisonRun) async -> Void) async throws -> MangaOCRComparisonReport {
        guard !running else { throw MangaOCREngineError.inferenceFailed(String(localized: "An OCR comparison is already running.")) }
        running = true
        defer { running = false }
        try Task.checkCancellation()
        let image = try MangaOCRProviderImage.decode(data)
        var report = MangaOCRComparisonReport(imageSHA256: try MangaOCRProviderImage.pixelSHA256(image),
            imageSize: CGSize(width: image.width, height: image.height), language: language,
            rightToLeft: rightToLeft, runs: [], processingMode: processingMode ?? (onProgress == nil ? .wholePage : .perRegion))
        for provider in providers {
            try Task.checkCancellation()
            let runID = UUID()
            let started = ContinuousClock.now
            let output: MangaOCRProviderOutput?
            let errorText: String?
            do {
                if provider.id.requiresLocalModels, let modelDirectoryError {
                    throw MangaOCRComparisonError.modelDirectoryUnavailable(modelDirectoryError)
                }
                if language != .japanese && (provider.id == .mangaOCR || provider.id == .mangaCTC) {
                    throw MangaOCRComparisonError.japaneseOnly
                }
                if processingMode != .wholePage, let onProgress {
                    output = try await provider.recognize(image, language: language, rightToLeft: rightToLeft) { page, completed, total in
                        try Task.checkCancellation()
                        let elapsed = started.duration(to: .now).components
                        try await onProgress(MangaOCRComparisonProgress(id: runID, providerID: provider.id,
                            page: page, completed: completed, total: total,
                            elapsedSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18))
                        try Task.checkCancellation()
                    }
                } else {
                    output = try await provider.recognize(image, language: language, rightToLeft: rightToLeft)
                }
                errorText = nil
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                output = nil
                errorText = error.localizedDescription
            }
            try Task.checkCancellation()
            let elapsed = started.duration(to: .now).components
            let run = MangaOCRComparisonRun(id: runID, providerID: provider.id,
                elapsedSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                output: output, error: errorText)
            report.runs.append(run)
            await onResult(run)
        }
        return report
    }
}
