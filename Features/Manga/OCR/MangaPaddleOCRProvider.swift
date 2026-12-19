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
        try await recognize(image, language: language, rightToLeft: rightToLeft, checkpoint: {})
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                   checkpoint: @escaping @Sendable () async throws -> Void) async throws -> MangaOCRProviderOutput {
        let result = try await recognizeRaw(image, rightToLeft: rightToLeft, checkpoint: checkpoint)
        guard language == .japanese else { return result }
        return try await Self.refineColumns(image, output: result, rightToLeft: rightToLeft, checkpoint: checkpoint,
            detectLines: Self.detectColumnLines, recognizeCrop: { try await recognizeRaw($0, rightToLeft: rightToLeft) })
    }

    private func recognizeRaw(_ image: CGImage, rightToLeft: Bool,
                              checkpoint: @Sendable () async throws -> Void = {}) async throws -> MangaOCRProviderOutput {
        struct Request: Encodable { let image: String; let rightToLeft: Bool }
        try Task.checkCancellation()
        try await checkpoint()
        let endpoint = try MangaPaddleOCRSettings.recognitionURL(for: serviceURL)
        let png = try MangaOCRProviderImage.png(image)
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 300
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Request(image: png.base64EncodedString(), rightToLeft: rightToLeft))
        do {
            try await checkpoint()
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
            try await checkpoint()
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
        return try await Self.recognizeLargeRegions(image, rightToLeft: rightToLeft,
            detectRegions: { try await Self.detectParagraphBounds($0, language: language) },
            recognizeTile: { try await recognizeRaw($0, rightToLeft: rightToLeft) }, onProgress: onProgress)
    }

    static func detectParagraphBounds(_ image: CGImage, language: MangaOCRLanguage = .japanese) async throws -> [CGRect] {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.recognitionLanguages = [Locale.Language(identifier: language == .english ? "en-US" : "ja-JP")]
        request.textRecognitionOptions.useLanguageCorrection = true
        request.textRecognitionOptions.automaticallyDetectLanguage = false
        let observations = try await request.perform(on: image, orientation: .up)
        return observations.flatMap { $0.document.paragraphs.map { paragraph in
            let box = paragraph.boundingRegion.boundingBox.cgRect
            return CGRect(x: box.minX * CGFloat(image.width), y: (1 - box.maxY) * CGFloat(image.height),
                width: box.width * CGFloat(image.width), height: box.height * CGFloat(image.height))
        } }
    }

    /// Every internal edge stays in a detected paragraph gap, preserving complete sentence context.
    static func safeAreaPlan(width: Int, height: Int, paragraphs: [CGRect]) -> [CGRect] {
        guard width > 0, height > 0 else { return [] }
        let w = CGFloat(width), h = CGFloat(height)
        let whole = CGRect(x: 0, y: 0, width: w, height: h)
        guard !paragraphs.isEmpty, paragraphs.count <= 4096,
              paragraphs.allSatisfy({ rect in
                  [rect.minX, rect.minY, rect.maxX, rect.maxY, rect.width, rect.height].allSatisfy(\.isFinite) &&
                      rect.width > 0 && rect.height > 0 && rect.minX >= 0 && rect.minY >= 0 &&
                      rect.maxX <= w + 0.01 && rect.maxY <= h + 0.01
              }) else { return [whole] }
        let protected = paragraphs.map { $0.insetBy(dx: -2, dy: -2).intersection(whole) }
        func ranges(extent: CGFloat, threshold: CGFloat, start: (CGRect) -> CGFloat, end: (CGRect) -> CGFloat) -> [(CGFloat, CGFloat)] {
            guard extent > threshold else { return [(0, extent)] }
            var merged: [(CGFloat, CGFloat)] = []
            for rect in protected.sorted(by: { start($0) < start($1) }) {
                if let last = merged.last, start(rect) <= last.1 {
                    merged[merged.count - 1].1 = max(last.1, end(rect))
                } else { merged.append((start(rect), end(rect))) }
            }
            var previous: CGFloat = 0
            var best: (cut: CGFloat, overlap: CGFloat)?
            for interval in merged + [(extent, extent)] {
                let lower = ceil(max(previous, extent * 0.3))
                let upper = floor(min(interval.0, extent * 0.7))
                if upper - lower >= 2 {
                    let cut = min(max((extent / 2).rounded(), lower + 1), upper - 1)
                    let overlap = min(48, cut - lower, upper - cut)
                    if best == nil || abs(cut - extent / 2) < abs(best!.cut - extent / 2) { best = (cut, overlap) }
                }
                previous = interval.1
            }
            guard let best else { return [(0, extent)] }
            return [(0, best.cut + best.overlap), (best.cut - best.overlap, extent)]
        }
        let columns = ranges(extent: w, threshold: 1536, start: { $0.minX }, end: { $0.maxX })
        let rows = ranges(extent: h, threshold: 768, start: { $0.minY }, end: { $0.maxY })
        return rows.flatMap { top, bottom in columns.map { left, right in
            CGRect(x: left, y: top, width: right - left, height: bottom - top)
        } }
    }

    /// Keep source pixels and page context; each area consumes exactly one remote request.
    static func recognizeLargeRegions(_ image: CGImage, rightToLeft: Bool,
        detectRegions: @Sendable (CGImage) async throws -> [CGRect] = { try await detectParagraphBounds($0) },
        recognizeTile: @Sendable (CGImage) async throws -> MangaOCRProviderOutput,
        onProgress: @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void) async throws -> MangaOCRProviderOutput {
        let size = CGSize(width: image.width, height: image.height)
        var page = MangaOCRPageResult(imageSize: size, blocks: [])
        try Task.checkCancellation()
        try await onProgress(page, 0, 0)
        var paragraphs: [CGRect] = []
        do { paragraphs = try await detectRegions(image) }
        catch is CancellationError { throw CancellationError() }
        catch { try Task.checkCancellation() }
        try Task.checkCancellation()
        try await onProgress(page, 0, 0)
        let tiles = safeAreaPlan(width: image.width, height: image.height, paragraphs: paragraphs)
        let order = MangaOCRReadingOrder.order(tiles, rightToLeft: rightToLeft)
        var entries: [(block: MangaOCRBlock, tile: Int, clipped: Bool)] = []
        var remote: MangaOCRProviderMetadata?
        var failures: [MangaOCRRegionFailure] = []
        try Task.checkCancellation()
        try await onProgress(page, 0, tiles.count)
        for (completed, index) in order.enumerated() {
            try Task.checkCancellation()
            // Callback failures invalidate the page and must escape recoverable HTTP errors.
            try await onProgress(page, completed, tiles.count)
            let tile = tiles[index]
            do {
                guard let crop = image.cropping(to: tile) else { throw MangaOCREngineError.imageUnavailable }
                let result = try await recognizeTile(crop)
                try Task.checkCancellation()
                guard result.page.imageSize == tile.size, result.page.blocks.count <= 4096 else {
                    throw MangaPaddleOCRError.invalidResponse
                }
                if let remote, remote.signature != result.metadata.signature || remote.device != result.metadata.device ||
                    remote.inputTransform != result.metadata.inputTransform || remote.maxPixels != result.metadata.maxPixels ||
                    remote.attention != result.metadata.attention { throw MangaPaddleOCRError.invalidResponse }
                let mapped = try result.page.blocks.map { block -> MangaOCRBlock in
                    func valid(_ rect: CGRect) -> Bool {
                        [rect.minX, rect.minY, rect.maxX, rect.maxY, rect.width, rect.height].allSatisfy(\.isFinite) &&
                            rect.width > 0 && rect.height > 0 && rect.minX >= 0 && rect.minY >= 0 &&
                            rect.maxX <= tile.width + 0.01 && rect.maxY <= tile.height + 0.01
                    }
                    guard valid(block.box), !block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          block.text.utf16.count <= 16_384 else { throw MangaPaddleOCRError.invalidResponse }
                    if block.lineBoxes != nil || block.lineTexts != nil {
                        guard let boxes = block.lineBoxes, let texts = block.lineTexts,
                              !boxes.isEmpty, boxes.count == texts.count, texts.joined() == block.text,
                              boxes.allSatisfy(valid) else { throw MangaPaddleOCRError.invalidResponse }
                    }
                    var mapped = block
                    mapped.box = block.box.offsetBy(dx: tile.minX, dy: tile.minY)
                    mapped.lineBoxes = block.lineBoxes?.map { $0.offsetBy(dx: tile.minX, dy: tile.minY) }
                    return mapped
                }
                if remote == nil { remote = result.metadata }
                for block in mapped {
                    let box = block.box
                    let margin: CGFloat = 2
                    let clipped = (tile.minX > 0 && box.minX <= tile.minX + margin) ||
                        (tile.minY > 0 && box.minY <= tile.minY + margin) ||
                        (tile.maxX < size.width && box.maxX >= tile.maxX - margin) ||
                        (tile.maxY < size.height && box.maxY >= tile.maxY - margin)
                    let duplicate = entries.firstIndex { other in
                        guard other.tile != index, other.block.text == block.text else { return false }
                        let shared = other.block.box.intersection(box)
                        return !shared.isNull && shared.width * shared.height >=
                            0.8 * max(other.block.box.width * other.block.box.height, box.width * box.height)
                    }
                    if let duplicate {
                        if entries[duplicate].clipped && !clipped { entries[duplicate] = (block, index, clipped) }
                    } else { entries.append((block, index, clipped)) }
                }
                failures += (result.regionFailures ?? []).map {
                    .init(index: completed + 1, box: $0.box.offsetBy(dx: tile.minX, dy: tile.minY), message: $0.message)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                failures.append(.init(index: completed + 1, box: tile, message: error.localizedDescription))
            }
            // Preserve independent parent sentences; never stitch text at a tile boundary.
            let readingOrder = MangaOCRReadingOrder.order(entries.map { $0.block.box }, rightToLeft: rightToLeft)
            page.blocks = readingOrder.map { entries[$0].block }
            try Task.checkCancellation()
            try await onProgress(page, completed + 1, tiles.count)
        }
        try Task.checkCancellation()
        return .init(page: page, metadata: .init(
            signature: "paddle-safe-areas-v2-\(remote?.signature ?? "not-run")",
            pipeline: "Paragraph-safe overlapping original-pixel areas (at most 4) + PaddleOCR-VL-1.6 spotting; independent parent blocks, no text stitching",
            device: remote?.device ?? "Remote device unknown", fallback: nil,
            inputTransform: remote?.inputTransform, processedSize: nil,
            maxPixels: remote?.maxPixels, attention: remote?.attention),
            regionFailures: failures.isEmpty ? nil : failures)
    }

    static func hasRecognizableText(_ text: String) -> Bool { MangaOCRColumnRefinement.hasRecognizableText(text) }

    static func needsColumnDetection(_ block: MangaOCRBlock) -> Bool { MangaOCRColumnRefinement.needsColumnDetection(block) }

    static func verticalColumns(_ detected: [CGRect], cropSize: CGSize, rightToLeft: Bool) -> [CGRect] {
        MangaOCRColumnRefinement.verticalColumns(detected, cropSize: cropSize, rightToLeft: rightToLeft)
    }

    private static func detectColumnLines(_ crop: CGImage) async throws -> [CGRect] {
        try await MangaOCRColumnRefinement.detectLines(crop)
    }

    static func refineColumns(_ image: CGImage, output: MangaOCRProviderOutput, rightToLeft: Bool,
        checkpoint: @Sendable () async throws -> Void = {},
        detectLines: @Sendable (CGImage) async throws -> [CGRect],
        recognizeCrop: @Sendable (CGImage) async throws -> MangaOCRProviderOutput) async throws -> MangaOCRProviderOutput {
        try await MangaOCRColumnRefinement.refineColumns(image, output: output, rightToLeft: rightToLeft,
            signaturePrefix: "paddle-columns-v1-", invalidResponse: MangaPaddleOCRError.invalidResponse,
            checkpoint: checkpoint, detectLines: detectLines, recognizeCrop: recognizeCrop)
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
