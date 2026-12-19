import CoreGraphics
import CoreImage
import Foundation
import Security

nonisolated enum MangaOXRError: LocalizedError {
    case invalidURL, invalidResponse, unavailable, timedOut, credential, insecureCredential
    case serviceError(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: String(localized: "Enter a valid HTTP or HTTPS OXR base URL without credentials, query, or fragment.")
        case .invalidResponse: String(localized: "The OXR service returned an invalid response.")
        case .unavailable: String(localized: "The OXR service is unavailable. Check the configured server and try again.")
        case .timedOut: String(localized: "The OXR request timed out. Try a smaller image or check the server.")
        case .credential: String(localized: "Unable to access the OXR API key in Keychain.")
        case .insecureCredential: String(localized: "An OXR API key requires an HTTPS server address.")
        case .serviceError(let code): String(localized: "The OXR service returned an error (code \(code)).")
        }
    }
}

nonisolated enum MangaOXRSettings {
    static let defaultsKey = "oxrServiceURL"
    static let defaultServiceURL = "http://127.0.0.1:19087/v1"

    static func endpoint(for address: String) throws -> URL {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace || $0.isNewline }),
              var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true,
              !components.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw MangaOXRError.invalidURL }
        components.scheme = scheme
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = "/" + ([components.path, "parse/sync"].filter { !$0.isEmpty }.joined(separator: "/"))
        guard let url = components.url else { throw MangaOXRError.invalidURL }
        return url
    }
}

/// Each endpoint has its own key, so changing servers never redirects an existing secret.
nonisolated enum MangaOXRCredentials {
    private static func query(_ endpoint: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: DevelopmentDataIsolation.keychainName("moe.shishamo.hoshi.oxr"),
         kSecAttrAccount as String: endpoint.absoluteString]
    }

    static func read(_ endpoint: URL) throws -> String? {
        var query = query(endpoint)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8), !value.isEmpty else { throw MangaOXRError.credential }
        return value
    }

    static func save(_ key: String, endpoint: URL) throws {
        guard endpoint.scheme == "https" else { throw MangaOXRError.insecureCredential }
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 4096,
              !value.contains(where: { $0.isNewline }) else { throw MangaOXRError.credential }
        let query = query(endpoint)
        let attributes = [kSecValueData as String: Data(value.utf8)]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query.merging(attributes) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw MangaOXRError.credential }
        } else if status != errSecSuccess { throw MangaOXRError.credential }
    }

    static func remove(_ endpoint: URL) throws {
        let status = SecItemDelete(query(endpoint) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw MangaOXRError.credential }
    }
}

private final class OXRNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

nonisolated struct MangaOXRProvider: MangaOCRProvider {
    let id = MangaOCRProviderID.oxr
    private let address: String
    private let session: URLSession
    static let maximumResponseBytes = 8 * 1024 * 1024

    init(address: String = UserDefaults.standard.string(forKey: MangaOXRSettings.defaultsKey) ?? MangaOXRSettings.defaultServiceURL,
         session: URLSession? = nil) {
        self.address = address
        if let session { self.session = session; return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 300
        config.httpShouldSetCookies = false
        config.urlCache = nil
        self.session = URLSession(configuration: config, delegate: OXRNoRedirect(), delegateQueue: nil)
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool) async throws -> MangaOCRProviderOutput {
        try await recognize(image, language: language, rightToLeft: rightToLeft, checkpoint: {})
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                   checkpoint: @escaping @Sendable () async throws -> Void) async throws -> MangaOCRProviderOutput {
        let output = try await recognizeRaw(image, rightToLeft: rightToLeft, checkpoint: checkpoint)
        guard language == .japanese else { return output }
        return try await Self.refineColumns(image, output: output, rightToLeft: rightToLeft, checkpoint: checkpoint,
            detectLines: MangaOCRColumnRefinement.detectLines,
            recognizeCrop: { try await recognizeColumn($0, rightToLeft: rightToLeft, checkpoint: checkpoint) })
    }

    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool,
                   onProgress: @escaping @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void) async throws -> MangaOCRProviderOutput {
        try Task.checkCancellation()
        try await onProgress(.init(imageSize: CGSize(width: image.width, height: image.height), blocks: []), 0, 0)
        let output = try await recognizeRaw(image, rightToLeft: rightToLeft)
        guard language == .japanese else {
            try await onProgress(output.page, 1, 1)
            try Task.checkCancellation()
            return output
        }
        return try await Self.refineColumns(image, output: output, rightToLeft: rightToLeft, onProgress: onProgress,
            detectLines: MangaOCRColumnRefinement.detectLines,
            recognizeCrop: { try await recognizeColumn($0, rightToLeft: rightToLeft) })
    }

    private func recognizeColumn(_ image: CGImage, rightToLeft: Bool,
                                 checkpoint: @Sendable () async throws -> Void = {}) async throws -> MangaOCRProviderOutput {
        let padded = try Self.paddedColumn(image)
        let output = try await recognizeRaw(padded, rightToLeft: rightToLeft, checkpoint: checkpoint)
        return try Self.columnOutput(output, originalSize: CGSize(width: image.width, height: image.height))
    }

    static let columnPadding = 8
    private static let columnContext = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])

    static func paddedColumnSize(width: Int, height: Int) throws -> (width: Int, height: Int) {
        let (paddedWidth, widthOverflow) = width.addingReportingOverflow(columnPadding * 2)
        let (paddedHeight, heightOverflow) = height.addingReportingOverflow(columnPadding * 2)
        guard width > 0, height > 0, !widthOverflow, !heightOverflow,
              paddedWidth <= MangaOCRProviderImage.maximumPixels / paddedHeight else { throw MangaOXRError.invalidResponse }
        return (paddedWidth, paddedHeight)
    }

    static func paddedColumn(_ image: CGImage) throws -> CGImage {
        // shortcut: 8px edge extension covers tested tight crops; revisit with new edge-glyph fixtures.
        let size = try paddedColumnSize(width: image.width, height: image.height)
        let source = CIImage(cgImage: image)
        let extent = CGRect(x: -columnPadding, y: -columnPadding, width: size.width, height: size.height)
        guard let result = columnContext.createCGImage(source.clampedToExtent(), from: extent) else {
            throw MangaOXRError.invalidResponse
        }
        return result
    }

    static func columnOutput(_ output: MangaOCRProviderOutput, originalSize: CGSize) throws -> MangaOCRProviderOutput {
        let padding = CGFloat(columnPadding)
        guard output.page.imageSize == CGSize(width: originalSize.width + padding * 2, height: originalSize.height + padding * 2),
              originalSize.width > 0, originalSize.height > 0 else { throw MangaOXRError.invalidResponse }
        let original = CGRect(origin: .zero, size: originalSize)
        let blocks = try output.page.blocks.map { block -> MangaOCRBlock in
            let box = block.box.offsetBy(dx: -padding, dy: -padding).intersection(original)
            guard !box.isNull, box.width > 0, box.height > 0 else { throw MangaOXRError.invalidResponse }
            var mapped = block
            mapped.box = box
            mapped.text = block.text.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            mapped.isVertical = true
            mapped.lineBoxes = nil
            mapped.lineTexts = nil
            return mapped
        }
        let ordered = blocks.map(\.box).sorted { $0.minY < $1.minY }
        var coveredHeight: CGFloat = 0
        var coveredEnd: CGFloat = 0
        for box in ordered {
            coveredHeight += max(0, box.maxY - max(coveredEnd, box.minY))
            coveredEnd = max(coveredEnd, box.maxY)
        }
        // Count the union of Y intervals, excluding holes and duplicate overlap.
        guard let first = ordered.first, coveredHeight >= originalSize.height * 0.75,
              first.minY <= originalSize.height * 0.15, coveredEnd >= originalSize.height * 0.85 else {
            throw MangaOXRError.invalidResponse
        }
        return .init(page: .init(imageSize: originalSize, blocks: blocks), metadata: output.metadata,
                     regionFailures: output.regionFailures)
    }

    static func refineColumns(_ image: CGImage, output: MangaOCRProviderOutput, rightToLeft: Bool,
        checkpoint: @Sendable () async throws -> Void = {},
        onProgress: (@Sendable (MangaOCRPageResult, Int, Int) async throws -> Void)? = nil,
        detectLines: @Sendable (CGImage) async throws -> [CGRect],
        recognizeCrop: @Sendable (CGImage) async throws -> MangaOCRProviderOutput) async throws -> MangaOCRProviderOutput {
        try await MangaOCRColumnRefinement.refineColumns(image, output: output, rightToLeft: rightToLeft,
            signaturePrefix: "oxr-columns-v1-", invalidResponse: MangaOXRError.invalidResponse,
            checkpoint: checkpoint, onProgress: onProgress, detectLines: detectLines, recognizeCrop: recognizeCrop)
    }

    private func recognizeRaw(_ image: CGImage, rightToLeft: Bool,
                              checkpoint: @Sendable () async throws -> Void = {}) async throws -> MangaOCRProviderOutput {
        try Task.checkCancellation()
        try await checkpoint()
        let endpoint = try MangaOXRSettings.endpoint(for: address)
        let apiKey = try MangaOXRCredentials.read(endpoint) ?? "dummy"
        if apiKey != "dummy" && endpoint.scheme != "https" { throw MangaOXRError.insecureCredential }
        let png = try MangaOCRProviderImage.png(image)
        let boundary = "Niratan-\(UUID().uuidString)"
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"api_key\"\r\n\r\n\(apiKey)\r\n")
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"output_formats\"\r\n\r\njson\r\n")
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"image.png\"\r\nContent-Type: image/png\r\n\r\n")
        body.append(png)
        append("\r\n--\(boundary)--\r\n")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            try await checkpoint()
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw MangaOXRError.invalidResponse }
            guard http.statusCode == 200 else { throw MangaOXRError.serviceError(http.statusCode) }
            guard response.expectedContentLength <= Self.maximumResponseBytes else { throw MangaOXRError.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.maximumResponseBytes else { throw MangaOXRError.invalidResponse }
                data.append(byte)
            }
            try Task.checkCancellation()
            try await checkpoint()
            return try Self.decode(data, imageSize: CGSize(width: image.width, height: image.height), rightToLeft: rightToLeft)
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            if error.code == .timedOut { throw MangaOXRError.timedOut }
            throw MangaOXRError.unavailable
        }
    }

    static func decode(_ data: Data, imageSize: CGSize, rightToLeft: Bool) throws -> MangaOCRProviderOutput {
        struct Response: Decodable {
            struct Page: Decodable {
                struct Size: Decodable { let w: Int; let h: Int }
                struct Block: Decodable { let type: String; let bbox: [Double]?; let content: String? }
                let page_size: Size
                let blocks: [Block]
            }
            struct Outputs: Decodable { let json: Pages; struct Pages: Decodable { let pages: [Page] } }
            struct Result: Decodable { let outputs: Outputs }
            struct Payload: Decodable { let result: Result? }
            let code: Int
            let data: Payload?
        }
        guard data.count <= maximumResponseBytes,
              let response = try? JSONDecoder().decode(Response.self, from: data) else { throw MangaOXRError.invalidResponse }
        guard response.code == 0 else { throw MangaOXRError.serviceError(response.code) }
        guard let pages = response.data?.result?.outputs.json.pages, pages.count == 1,
              Double(pages[0].page_size.w) == imageSize.width, Double(pages[0].page_size.h) == imageSize.height,
              pages[0].blocks.count <= 4096 else { throw MangaOXRError.invalidResponse }
        let textTypes: Set<String> = ["text", "title", "caption", "footnote", "page-header", "page-footer", "stamp"]
        var totalBytes = 0
        let blocks = try pages[0].blocks.compactMap { block -> MangaOCRBlock? in
            guard textTypes.contains(block.type.lowercased()) else { return nil }
            guard let content = block.content, let bbox = block.bbox else { throw MangaOXRError.invalidResponse }
            let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return nil }
            totalBytes += text.utf8.count
            guard bbox.count == 4, bbox.allSatisfy(\.isFinite),
                  bbox[0] >= 0, bbox[1] >= 0,
                  bbox[2] > bbox[0], bbox[3] > bbox[1],
                  bbox[2] <= imageSize.width + 0.01, bbox[3] <= imageSize.height + 0.01,
                  text.utf16.count <= 16_384, totalBytes <= 1_048_576 else { throw MangaOXRError.invalidResponse }
            let box = CGRect(x: bbox[0], y: bbox[1], width: bbox[2] - bbox[0], height: bbox[3] - bbox[1])
            return MangaOCRBlock(box: box, isVertical: MangaLocalOCREngine.isVerticalBlock(box), text: text, insideBubble: false)
        }
        let order = MangaOCRReadingOrder.order(blocks.map(\.box), rightToLeft: rightToLeft)
        return MangaOCRProviderOutput(page: .init(imageSize: imageSize, blocks: order.map { blocks[$0] }),
            metadata: .init(signature: "oxr-parse-sync-v1", pipeline: "OXR layout and region recognition", device: "OXR server", fallback: nil))
    }
}
