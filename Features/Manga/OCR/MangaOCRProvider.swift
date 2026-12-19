import CoreGraphics
import Foundation

nonisolated enum MangaOCRProviderID: String, CaseIterable, Codable, Sendable {
    case mangaOCR, mangaCTC, appleVision, paddleVL, oxr

    var requiresLocalModels: Bool { self != .paddleVL && self != .oxr }

    var title: String {
        switch self {
        case .mangaOCR: "MangaOCR"
        case .mangaCTC: "PP-OCRv6 Manga CTC"
        case .appleVision: "Apple Vision"
        case .paddleVL: "PaddleOCR-VL-1.6 (spotting)"
        case .oxr: "OXR"
        }
    }
}

nonisolated struct MangaOCRProviderMetadata: Codable, Sendable {
    let signature: String
    let pipeline: String
    let device: String
    let fallback: String?
    var inputTransform: String? = nil
    var processedSize: CGSize? = nil
    var maxPixels: Int? = nil
    var attention: String? = nil
}

nonisolated struct MangaOCRRegionFailure: Codable, Sendable, Equatable {
    let index: Int
    let box: CGRect
    let message: String
}

nonisolated struct MangaOCRProviderOutput: Codable, Sendable {
    let page: MangaOCRPageResult
    let metadata: MangaOCRProviderMetadata
    var regionFailures: [MangaOCRRegionFailure]? = nil
}

/// Complete page pipelines, not interchangeable bare text-recognition models.
nonisolated protocol MangaOCRProvider: Sendable {
    var id: MangaOCRProviderID { get }
    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool) async throws -> MangaOCRProviderOutput
    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                   checkpoint: @escaping @Sendable () async throws -> Void) async throws -> MangaOCRProviderOutput
    /// Cumulative page snapshots; counts include empty detected regions, or one whole-page fallback operation.
    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                   onProgress: @escaping @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void) async throws -> MangaOCRProviderOutput
}

extension MangaOCRProvider {
    nonisolated func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                              checkpoint: @escaping @Sendable () async throws -> Void) async throws -> MangaOCRProviderOutput {
        try await checkpoint()
        let output = try await recognize(image, language: language, rightToLeft: rightToLeft)
        try await checkpoint()
        return output
    }

    nonisolated func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                              onProgress: @escaping @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void) async throws -> MangaOCRProviderOutput {
        try Task.checkCancellation()
        try await onProgress(.init(imageSize: CGSize(width: image.width, height: image.height), blocks: []), 0, 1)
        try Task.checkCancellation()
        let output = try await recognize(image, language: language, rightToLeft: rightToLeft)
        try Task.checkCancellation()
        try await onProgress(output.page, 1, 1)
        try Task.checkCancellation()
        return output
    }
}

nonisolated enum MangaOCRProviders {
    static func provider(_ id: MangaOCRProviderID, modelDirectory: URL? = nil) -> any MangaOCRProvider {
        if id == .paddleVL { return MangaPaddleOCRProvider() }
        if id == .oxr { return MangaOXRProvider() }
        let store = modelDirectory.map { MangaOCRModelStore(directory: $0) } ?? .shared
        let engine = modelDirectory == nil ? MangaLocalOCREngine.shared : MangaLocalOCREngine(store: store)
        return switch id {
        case .mangaOCR: MangaLocalOCRProvider(model: .mangaOCR, engine: engine)
        case .mangaCTC: MangaLocalOCRProvider(model: .mangaCTC, engine: engine)
        case .appleVision: MangaAppleVisionProvider(store: store, localEngine: engine)
        case .paddleVL: MangaPaddleOCRProvider()
        case .oxr: MangaOXRProvider()
        }
    }
}

nonisolated struct MangaLocalOCRProvider: MangaOCRProvider {
    let model: MangaLocalOCRModel
    let engine: MangaLocalOCREngine
    var id: MangaOCRProviderID { model == .mangaOCR ? .mangaOCR : .mangaCTC }

    init(model: MangaLocalOCRModel, engine: MangaLocalOCREngine = .shared) {
        self.model = model
        self.engine = engine
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool) async throws -> MangaOCRProviderOutput {
        try await recognizePage(image, rightToLeft: rightToLeft, onProgress: nil)
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                   onProgress: @escaping @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void) async throws -> MangaOCRProviderOutput {
        try await recognizePage(image, rightToLeft: rightToLeft, onProgress: onProgress)
    }

    private func recognizePage(_ image: CGImage, rightToLeft: Bool,
                              onProgress: (@Sendable (MangaOCRPageResult, Int, Int) async throws -> Void)?) async throws -> MangaOCRProviderOutput {
        try Task.checkCancellation()
        let result: (page: MangaOCRPageResult, failures: [MangaOCRRegionFailure])
        if let onProgress {
            result = try await engine.recognizeWithFailures(image, model: model, rightToLeft: rightToLeft, onProgress: onProgress)
        } else {
            result = (try await engine.recognize(image, model: model, rightToLeft: rightToLeft), [])
        }
        try Task.checkCancellation()
        return MangaOCRProviderOutput(page: result.page, metadata: MangaOCRProviderMetadata(
            signature: engine.engineSignature(for: model),
            pipeline: model == .mangaOCR
                ? "RT-DETR + PP-OCRv6 line detection; MangaOCR blocks / PP-OCRv6 horizontal lines (Japanese)"
                : "RT-DETR + PP-OCRv6 line detection + Kellenok manga CTC (Japanese)",
            device: "ONNX Runtime CPU", fallback: nil
        ), regionFailures: result.failures.isEmpty ? nil : result.failures)
    }
}

nonisolated struct MangaAppleVisionProvider: MangaOCRProvider {
    let id = MangaOCRProviderID.appleVision
    let store: MangaOCRModelStore
    let japanese: MangaVisionOCREngine
    let english: MangaVisionOCREngine

    init(store: MangaOCRModelStore = .shared, localEngine: MangaLocalOCREngine = .shared) {
        self.store = store
        japanese = MangaVisionOCREngine(localEngine: localEngine)
        var configuration = MangaVisionOCRConfiguration()
        configuration.languages = ["en-US"]
        english = MangaVisionOCREngine(configuration: configuration, localEngine: localEngine)
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool) async throws -> MangaOCRProviderOutput {
        try await recognizePage(image, language: language, rightToLeft: rightToLeft, onProgress: nil)
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                   onProgress: @escaping @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void) async throws -> MangaOCRProviderOutput {
        try await recognizePage(image, language: language, rightToLeft: rightToLeft, onProgress: onProgress)
    }

    private func recognizePage(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                              onProgress: (@Sendable (MangaOCRPageResult, Int, Int) async throws -> Void)?) async throws -> MangaOCRProviderOutput {
        let engine = language == .english ? english : japanese
        let result = try await engine.recognizeWithLayout(image, rightToLeft: rightToLeft,
            continueOnRegionFailure: onProgress != nil, onProgress: onProgress ?? { _, _, _ in })
        try Task.checkCancellation()
        let suffix = result.usedDetector ? "detector-\(store.fingerprint(for: .textDetector))" : "page"
        return MangaOCRProviderOutput(page: result.page, metadata: MangaOCRProviderMetadata(
            signature: "\(engine.engineSignature)-\(suffix)-\(language.rawValue)",
            pipeline: result.usedDetector ? "RT-DETR crops + Apple Vision documents" : "Apple Vision whole-page documents",
            device: "Apple Vision (system managed)", fallback: result.fallback
        ), regionFailures: result.failures.isEmpty ? nil : result.failures)
    }
}
