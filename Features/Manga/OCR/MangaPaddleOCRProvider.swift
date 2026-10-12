import CoreGraphics
import Foundation

nonisolated enum MangaPaddleOCRError: LocalizedError {
    case invalidServiceURL, invalidResponse, unavailable, serviceError, timedOut
    var errorDescription: String? {
        switch self {
        case .invalidServiceURL: String(localized: "Enter a valid HTTP or HTTPS PaddleOCR server address without credentials, a path, query, or fragment.")
        case .invalidResponse: String(localized: "The PaddleOCR service returned an invalid response.")
        case .unavailable: String(localized: "The PaddleOCR service is unavailable. Check the configured server and try again.")
        case .timedOut: String(localized: "The PaddleOCR request timed out. Try a smaller image or check the configured server.")
        case .serviceError: String(localized: "The PaddleOCR service returned an error.")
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
    private let store: MangaOCRModelStore
    private let localEngine: MangaLocalOCREngine
    static let maximumResponseBytes = 4 * 1024 * 1024

    init(serviceURL: String = MangaPaddleOCRSettings.serviceURL(), session: URLSession? = nil,
         store: MangaOCRModelStore = .shared, localEngine: MangaLocalOCREngine = .shared) {
        self.serviceURL = serviceURL
        self.store = store
        self.localEngine = localEngine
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
            guard http.statusCode == 200 else { throw MangaPaddleOCRError.serviceError }
            guard response.expectedContentLength <= Self.maximumResponseBytes else { throw MangaPaddleOCRError.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.maximumResponseBytes else { throw MangaPaddleOCRError.invalidResponse }
                data.append(byte)
            }
            try Task.checkCancellation()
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
        let regions = try await localEngine.detectTextRegions(image)
        return try await Self.recognizeDetected(image, regions: regions,
            detectorSignature: store.fingerprint(for: .textDetector), rightToLeft: rightToLeft,
            recognizeCrop: { crop in try await recognize(crop, language: language, rightToLeft: rightToLeft) },
            onProgress: onProgress)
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
            let result = try await recognizeCrop(crop)
            try Task.checkCancellation()
            guard result.page.imageSize == CGSize(width: crop.width, height: crop.height) else {
                throw MangaPaddleOCRError.invalidResponse
            }
            if let remote, remote.signature != result.metadata.signature || remote.device != result.metadata.device {
                throw MangaPaddleOCRError.invalidResponse
            }
            remote = result.metadata
            if let block = mergedBlock(result.page.blocks, region: regions[index], box: box,
                                       offset: padded.origin, rightToLeft: rightToLeft) {
                page.blocks.append(block)
            }
            try await onProgress(page, completed + 1, order.count)
        }
        try Task.checkCancellation()
        return MangaOCRProviderOutput(page: page, metadata: MangaOCRProviderMetadata(
            signature: "paddle-detector-crops-v1-\(detectorSignature)-\(remote?.signature ?? "not-run")",
            pipeline: "RT-DETR + PaddleOCR-VL-1.6 detector-crops; each crop uses an independent input pixel budget",
            device: remote?.device ?? "Remote inference not run", fallback: nil,
            inputTransform: remote?.inputTransform, processedSize: nil,
            maxPixels: remote?.maxPixels, attention: remote?.attention))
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
        let vertical = MangaOCRLineLayout.voteOrientation(lines.map { $0.0 })
            ?? MangaLocalOCREngine.isVerticalBlock(box)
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
