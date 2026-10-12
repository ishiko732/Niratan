import CoreGraphics
import Foundation
import Vision

nonisolated enum MangaPaddleOCRError: LocalizedError {
    case invalidServiceURL, invalidResponse, unavailable, timedOut
    case serviceError(status: Int), incompleteOutput(status: Int), outputTooLarge(status: Int), inferenceUnavailable(status: Int)
    var errorDescription: String? {
        switch self {
        case .invalidServiceURL: String(localized: "Enter a valid HTTP or HTTPS PaddleOCR server address without credentials, a path, query, or fragment.")
        case .invalidResponse: String(localized: "The PaddleOCR service returned an invalid response.")
        case .unavailable: String(localized: "The PaddleOCR service is unavailable. Check the configured server and try again.")
        case .timedOut: String(localized: "The PaddleOCR request timed out. Try a smaller image or check the configured server.")
        case .serviceError(let status): String(localized: "The PaddleOCR service returned an error (HTTP \(status)).")
        case .incompleteOutput(let status): String(localized: "PaddleOCR returned incomplete or invalid model output (HTTP \(status)). Try a smaller region.")
        case .outputTooLarge(let status): String(localized: "PaddleOCR output exceeded the response limit (HTTP \(status)). Try a smaller region.")
        case .inferenceUnavailable(let status): String(localized: "PaddleOCR inference is unavailable (HTTP \(status)). Check the model and server.")
        }
    }
}

nonisolated enum MangaPaddleOCRSettings {
    static let defaultsKey = "paddleOCRServiceURL"
    static let defaultServiceURL = "http://127.0.0.1:19086"

    static func serviceURL(defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: defaultsKey) ?? defaultServiceURL
    }

    static func recognitionURL(for address: String) throws -> URL {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace || $0.isNewline }),
              var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              components.port.map({ (1...65535).contains($0) }) ?? true
        else { throw MangaPaddleOCRError.invalidServiceURL }
        components.scheme = scheme
        components.path = "/recognize"
        guard let url = components.url else { throw MangaPaddleOCRError.invalidServiceURL }
        return url
    }
}

/// Screenshot uploads must never follow redirects to another destination.
private final class MangaOCRNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

}

nonisolated struct MangaPaddleOCRProvider: MangaOCRProvider {
    let id = MangaOCRProviderID.paddleVL
    private let session: URLSession
    private let serviceURL: String
    static let maximumResponseBytes = 4 * 1024 * 1024

    init(serviceURL: String = MangaPaddleOCRSettings.serviceURL(), session: URLSession? = nil) {
        self.serviceURL = serviceURL
        if let session { self.session = session; return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 300
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: configuration, delegate: MangaOCRNoRedirect(), delegateQueue: nil)
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool) async throws -> MangaOCRProviderOutput {
        struct Request: Encodable { let image: String; let rightToLeft: Bool }
        try Task.checkCancellation()
        let endpoint = try MangaPaddleOCRSettings.recognitionURL(for: serviceURL)
        let png = try MangaOCRProviderImage.png(image)
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 300
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Request(image: png.base64EncodedString(), rightToLeft: rightToLeft))
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw MangaPaddleOCRError.invalidResponse }
            let successful = http.statusCode == 200
            let limit = successful ? Self.maximumResponseBytes : 4096
            guard response.expectedContentLength <= limit else {
                throw successful ? MangaPaddleOCRError.invalidResponse : MangaPaddleOCRError.serviceError(status: http.statusCode)
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else {
                    throw successful ? MangaPaddleOCRError.invalidResponse : MangaPaddleOCRError.serviceError(status: http.statusCode)
                }
                data.append(byte)
            }
            try Task.checkCancellation()
            guard successful else { throw Self.serviceError(status: http.statusCode, body: data) }
            return try Self.decode(data, imageSize: CGSize(width: image.width, height: image.height), rightToLeft: rightToLeft)
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            if error.code == .timedOut { throw MangaPaddleOCRError.timedOut }
            throw MangaPaddleOCRError.unavailable
        }
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                   onProgress: @escaping @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void) async throws -> MangaOCRProviderOutput {
        _ = try MangaPaddleOCRSettings.recognitionURL(for: serviceURL)
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.recognitionLanguages = [Locale.Language(identifier: language == .english ? "en-US" : "ja-JP")]
        request.textRecognitionOptions.useLanguageCorrection = true
        request.textRecognitionOptions.automaticallyDetectLanguage = false
        let observations = try await request.perform(on: image, orientation: .up)
        try Task.checkCancellation()
        let size = CGSize(width: image.width, height: image.height)
        let paragraphs = observations.flatMap { observation in
            observation.document.paragraphs.map { paragraph in
                paragraph.lines.map { line in
                    let normalized = line.boundingRegion.boundingBox.cgRect
                    return MangaVisionOCREngine.Line(text: line.transcript,
                        rect: CGRect(x: normalized.minX * size.width, y: (1 - normalized.maxY) * size.height,
                                     width: normalized.width * size.width, height: normalized.height * size.height), confidence: 1)
                }
            }
        }
        let regions = Self.paragraphRegions(paragraphs, imageSize: size)
        return try await Self.recognizeDetected(image, regions: regions,
            detectorSignature: "apple-vision-paragraphs-v2-\(language.rawValue)", rightToLeft: rightToLeft,
            recognizeCrop: { crop in try await recognize(crop, language: language, rightToLeft: rightToLeft) },
            onProgress: onProgress)
    }

    static func paragraphRegions(_ paragraphs: [[MangaVisionOCREngine.Line]], imageSize: CGSize) -> [MangaDetectedTextRegion] {
        paragraphs.compactMap { lines in
            let boxes = lines.compactMap { line -> CGRect? in
                let rect = line.rect
                guard hasRecognizableText(line.text),
                      [rect.minX, rect.minY, rect.maxX, rect.maxY, rect.width, rect.height].allSatisfy(\.isFinite),
                      rect.width > 0, rect.height > 0 else { return nil }
                let clipped = rect.ocrClamped(width: imageSize.width, height: imageSize.height)
                return clipped.width > 0 && clipped.height > 0 ? clipped : nil
            }
            guard let first = boxes.first else { return nil }
            // Keep all meaningful lines in one paragraph together for the mining sentence.
            let box = boxes.dropFirst().reduce(first) { $0.union($1) }
            return MangaDetectedTextRegion(rect: box, score: 0, classID: 2, insideBubble: false)
        }
    }

    static func hasRecognizableText(_ text: String) -> Bool {
        // Bubble edges can be read as isolated punctuation, which has no lookup target.
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    static func recognizeDetected(_ image: CGImage, regions: [MangaDetectedTextRegion],
        detectorSignature: String, rightToLeft: Bool,
        recognizeCrop: @Sendable (CGImage) async throws -> MangaOCRProviderOutput,
        onProgress: @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void) async throws -> MangaOCRProviderOutput {
        try Task.checkCancellation()
        guard regions.count <= 128 else { throw MangaPaddleOCRError.invalidResponse }
        let size = CGSize(width: image.width, height: image.height)
        var page = MangaOCRPageResult(imageSize: size, blocks: [])
        let boxes = try regions.map { region in
            let rect = region.rect
            guard [rect.minX, rect.minY, rect.maxX, rect.maxY, rect.width, rect.height].allSatisfy(\.isFinite),
                  rect.width > 0, rect.height > 0 else { throw MangaPaddleOCRError.invalidResponse }
            let box = rect.ocrClamped(width: size.width, height: size.height).integral
            guard box.width >= 2, box.height >= 2 else { throw MangaPaddleOCRError.invalidResponse }
            return box
        }
        let order = MangaOCRReadingOrder.order(boxes, rightToLeft: rightToLeft)
        var remote: MangaOCRProviderMetadata?
        try await onProgress(page, 0, order.count)
        for (completed, index) in order.enumerated() {
            try Task.checkCancellation()
            let box = boxes[index]
            let padding = max(4, min(box.width, box.height) * 0.08)
            let padded = box.insetBy(dx: -padding, dy: -padding)
                .ocrClamped(width: size.width, height: size.height).integral
            guard let crop = image.cropping(to: padded) else { throw MangaOCREngineError.imageUnavailable }
            let canvas = try Self.prepareCrop(crop)
            let result = try await recognizeCrop(canvas.image)
            try Task.checkCancellation()
            guard result.page.imageSize == CGSize(width: canvas.image.width, height: canvas.image.height) else {
                throw MangaPaddleOCRError.invalidResponse
            }
            if let remote, remote.signature != result.metadata.signature || remote.device != result.metadata.device {
                throw MangaPaddleOCRError.invalidResponse
            }
            remote = result.metadata
            let restored = try Self.removeMargin(result.page, contentRect: canvas.contentRect)
            if let block = mergedBlock(restored.blocks, region: regions[index], box: box,
                                       offset: padded.origin, rightToLeft: rightToLeft) {
                page.blocks.append(block)
            }
            try await onProgress(page, completed + 1, order.count)
        }
        try Task.checkCancellation()
        return MangaOCRProviderOutput(page: page, metadata: MangaOCRProviderMetadata(
            signature: "paddle-detector-crops-white-margin-v1-\(detectorSignature)-\(remote?.signature ?? "not-run")",
            pipeline: "Apple Vision paragraph regions + PaddleOCR-VL-1.6 detector-crops with narrow-crop white-margin-v1; each crop uses an independent input pixel budget",
            device: remote?.device ?? "Remote inference not run", fallback: nil,
            inputTransform: remote?.inputTransform, processedSize: nil,
            maxPixels: remote?.maxPixels, attention: remote?.attention))
    }

    static func cropCanvas(sourceSize: CGSize) throws -> (size: CGSize, contentRect: CGRect) {
        guard sourceSize.width.isFinite, sourceSize.height.isFinite,
              sourceSize.width > 0, sourceSize.height > 0,
              sourceSize.width.rounded() == sourceSize.width, sourceSize.height.rounded() == sourceSize.height,
              sourceSize.width <= 8192, sourceSize.height <= 8192 else { throw MangaOCREngineError.imageUnavailable }
        let short = min(sourceSize.width, sourceSize.height)
        let long = max(sourceSize.width, sourceSize.height)
        let margin = long / short >= 3 ? max(26, floor(short * 0.4)) : 0
        var size = CGSize(width: sourceSize.width + margin * 2, height: sourceSize.height + margin * 2)
        if margin > 0 {
            if sourceSize.width <= sourceSize.height { size.width = max(128, size.width) }
            else { size.height = max(128, size.height) }
        }
        guard size.width <= 8192, size.height <= 8192,
              size.width * size.height <= CGFloat(MangaOCRProviderImage.maximumPixels) else { throw MangaOCREngineError.imageUnavailable }
        let content = CGRect(x: floor((size.width - sourceSize.width) / 2), y: floor((size.height - sourceSize.height) / 2),
                             width: sourceSize.width, height: sourceSize.height)
        return (size, content)
    }

    static func prepareCrop(_ image: CGImage) throws -> (image: CGImage, contentRect: CGRect) {
        let plan = try cropCanvas(sourceSize: CGSize(width: image.width, height: image.height))
        if plan.contentRect.origin == .zero { return (image, plan.contentRect) }
        guard let context = CGContext(data: nil, width: Int(plan.size.width), height: Int(plan.size.height),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw MangaOCREngineError.imageUnavailable }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: plan.size))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: plan.contentRect.minX,
            y: plan.size.height - plan.contentRect.maxY, width: CGFloat(image.width), height: CGFloat(image.height)))
        guard let canvas = context.makeImage() else { throw MangaOCREngineError.imageUnavailable }
        return (canvas, plan.contentRect)
    }

    static func removeMargin(_ page: MangaOCRPageResult, contentRect: CGRect) throws -> MangaOCRPageResult {
        guard contentRect.minX >= 0, contentRect.minY >= 0, contentRect.width > 0, contentRect.height > 0,
              contentRect.maxX <= page.imageSize.width, contentRect.maxY <= page.imageSize.height else {
            throw MangaPaddleOCRError.invalidResponse
        }
        func restore(_ rect: CGRect) throws -> CGRect? {
            guard [rect.minX, rect.minY, rect.maxX, rect.maxY, rect.width, rect.height].allSatisfy(\.isFinite),
                  rect.width > 0, rect.height > 0 else { throw MangaPaddleOCRError.invalidResponse }
            let clipped = rect.intersection(contentRect)
            guard !clipped.isNull, !clipped.isEmpty else { return nil }
            return clipped.offsetBy(dx: -contentRect.minX, dy: -contentRect.minY)
        }
        let blocks = try page.blocks.compactMap { block -> MangaOCRBlock? in
            guard let box = try restore(block.box) else { return nil }
            var updated = block
            updated.box = box
            if block.lineBoxes != nil || block.lineTexts != nil {
                guard let boxes = block.lineBoxes, let texts = block.lineTexts, boxes.count == texts.count else {
                    throw MangaPaddleOCRError.invalidResponse
                }
                var lines: [(CGRect, String)] = []
                for (rect, text) in zip(boxes, texts) { if let rect = try restore(rect) { lines.append((rect, text)) } }
                guard !lines.isEmpty else { return nil }
                updated.lineBoxes = lines.map { $0.0 }
                updated.lineTexts = lines.map { $0.1 }
                updated.text = lines.map { $0.1 }.joined()
            }
            return updated
        }
        return MangaOCRPageResult(imageSize: contentRect.size, blocks: blocks)
    }

    private static func mergedBlock(_ blocks: [MangaOCRBlock], region: MangaDetectedTextRegion,
                                    box: CGRect, offset: CGPoint, rightToLeft: Bool) -> MangaOCRBlock? {
        let lines = blocks.flatMap { block -> [(CGRect, String)] in
            if let boxes = block.lineBoxes, let texts = block.lineTexts, boxes.count == texts.count, !boxes.isEmpty {
                return zip(boxes, texts).map { ($0.offsetBy(dx: offset.x, dy: offset.y), $1) }
            }
            return [(block.box.offsetBy(dx: offset.x, dy: offset.y), block.text)]
        }
        guard !lines.isEmpty else { return nil }
        let vertical = box.height > box.width * 2 ? true
            : (MangaOCRLineLayout.voteOrientation(lines.map { $0.0 }) ?? MangaLocalOCREngine.isVerticalBlock(box))
        let kept = MangaOCRLineLayout.nonRubyIndices(lines.map { $0.0 }, vertical: vertical)
        let order = MangaOCRReadingOrder.order(kept.map { lines[$0].0 }, rightToLeft: vertical && rightToLeft)
        let ordered = order.map { lines[kept[$0]] }
        let text = ordered.map { $0.1 }.joined()
        guard !text.isEmpty else { return nil }
        // Keep a complete detector region as the mining sentence, even when spotting returns separate lines.
        let bounds = ordered.reduce(box) { $0.union($1.0) }
        return MangaOCRBlock(box: bounds, isVertical: vertical, text: text,
            lineBoxes: ordered.map { $0.0 }, lineTexts: ordered.map { $0.1 },
            score: region.score, insideBubble: region.insideBubble)
    }

    static func serviceError(status: Int, body: Data) -> MangaPaddleOCRError {
        guard body.count <= 4096, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let code = object["error"] as? String else { return .serviceError(status: status) }
        switch (status, code) {
        case (502, "invalid_or_incomplete_model_output"): return .incompleteOutput(status: status)
        case (502, "output_too_large"): return .outputTooLarge(status: status)
        case (503, "inference_unavailable"): return .inferenceUnavailable(status: status)
        default: return .serviceError(status: status)
        }
    }

    static func decode(_ data: Data, imageSize: CGSize, rightToLeft: Bool = true) throws -> MangaOCRProviderOutput {
        struct Response: Decodable {
            struct Block: Decodable { let box: [Double]; let text: String; let isVertical: Bool }
            struct Metadata: Decodable {
                struct Size: Decodable { let width: Int; let height: Int }
                let modelRevision: String
                let device: String
                let mode: String
                let dtype: String?
                let maxPixels: Int
                let attention: String
                let inputTransform: String
                let processedSize: Size
            }
            let width: Int
            let height: Int
            let blocks: [Block]
            let metadata: Metadata
        }
        guard data.count <= maximumResponseBytes,
              let response = try? JSONDecoder().decode(Response.self, from: data),
              response.width > 0, response.height > 0,
              Double(response.width) == imageSize.width, Double(response.height) == imageSize.height,
              response.blocks.count <= 4096,
              response.metadata.mode == "spotting",
              response.metadata.modelRevision.count == 40,
              response.metadata.modelRevision.allSatisfy({ $0.isHexDigit }),
              !response.metadata.device.isEmpty, response.metadata.device.utf8.count <= 128,
              (response.metadata.dtype?.utf8.count ?? 0) <= 64,
              response.metadata.maxPixels > 0, response.metadata.maxPixels <= 1_605_632,
              response.metadata.processedSize.width > 0, response.metadata.processedSize.height > 0,
              response.metadata.processedSize.width <= response.metadata.maxPixels / response.metadata.processedSize.height,
              ["sdpa", "eager"].contains(response.metadata.attention),
              !response.metadata.inputTransform.isEmpty, response.metadata.inputTransform.utf8.count <= 256
        else { throw MangaPaddleOCRError.invalidResponse }
        var textBytes = 0
        let blocks = try response.blocks.map { block -> MangaOCRBlock in
            textBytes += block.text.utf8.count
            guard block.box.count == 4, block.box.allSatisfy(\.isFinite),
                  block.box[0] >= 0, block.box[1] >= 0, block.box[2] > 0, block.box[3] > 0,
                  block.box[0] + block.box[2] <= imageSize.width + 0.01,
                  block.box[1] + block.box[3] <= imageSize.height + 0.01,
                  !block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  block.text.utf16.count <= 16_384, textBytes <= 1_048_576
            else { throw MangaPaddleOCRError.invalidResponse }
            return MangaOCRBlock(box: CGRect(x: block.box[0], y: block.box[1], width: block.box[2], height: block.box[3]),
                                 isVertical: block.isVertical, text: block.text, insideBubble: false)
        }
        let order = MangaOCRReadingOrder.order(blocks.map(\.box), rightToLeft: rightToLeft)
        return MangaOCRProviderOutput(page: MangaOCRPageResult(imageSize: imageSize, blocks: order.map { blocks[$0] }),
            metadata: MangaOCRProviderMetadata(signature: "paddle-vl-1.6-spotting-v1-\(response.metadata.modelRevision)-\(response.metadata.inputTransform)-\(response.metadata.maxPixels)-\(response.metadata.attention)-\(response.metadata.dtype ?? "unspecified")",
                pipeline: "PaddleOCR-VL-1.6 spotting + Niratan reading order (no PP-DocLayout); input \(response.metadata.processedSize.width)×\(response.metadata.processedSize.height), budget \(response.metadata.maxPixels) px",
                device: response.metadata.device + (response.metadata.dtype.map { " (\($0))" } ?? ""), fallback: nil,
                inputTransform: response.metadata.inputTransform,
                processedSize: CGSize(width: response.metadata.processedSize.width, height: response.metadata.processedSize.height),
                maxPixels: response.metadata.maxPixels, attention: response.metadata.attention))
    }
}
