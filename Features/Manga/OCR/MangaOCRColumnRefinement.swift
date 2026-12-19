import CoreGraphics
import Foundation

/// Bounded, atomic vertical-column repair shared by remote OCR providers.
nonisolated enum MangaOCRColumnRefinement {
    static func hasRecognizableText(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private static func mergedBlock(_ blocks: [MangaOCRBlock], region: MangaDetectedTextRegion,
                                    box: CGRect, offset: CGPoint, rightToLeft: Bool) -> MangaOCRBlock? {
        let lines = blocks.flatMap { block -> [(CGRect, String, Bool)] in
            if let boxes = block.lineBoxes, let texts = block.lineTexts, boxes.count == texts.count, !boxes.isEmpty,
               texts.joined() == block.text {
                return zip(boxes, texts).map { ($0.offsetBy(dx: offset.x, dy: offset.y), $1, true) }
            }
            return [(block.box.offsetBy(dx: offset.x, dy: offset.y), block.text, false)]
        }
        guard !lines.isEmpty else { return nil }
        let vertical = MangaOCRLineLayout.voteOrientation(lines.filter { $0.2 }.map { $0.0 })
            ?? (box.height > box.width * 2 ? true
                : (MangaOCRLineLayout.voteOrientation(lines.map { $0.0 }) ?? MangaLocalOCREngine.isVerticalBlock(box)))
        // Refined columns are already body text; coarse neighbour widths must not classify them as ruby again.
        let nonRuby = Set(MangaOCRLineLayout.nonRubyIndices(lines.map { $0.0 }, vertical: vertical, thinRatio: 0))
        let kept = lines.indices.filter { lines[$0].2 || !MangaOCRRegionBuilder.isKanaOnly(lines[$0].1) || nonRuby.contains($0) }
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

    /// Candidate ranking only limits local work; actual geometry must confirm vertical columns.
    static func needsColumnDetection(_ block: MangaOCRBlock) -> Bool {
        let validLines = block.lineBoxes.map { boxes in
            !boxes.isEmpty && boxes.count == block.lineTexts?.count && block.lineTexts?.joined() == block.text &&
                boxes.allSatisfy { $0.width > 0 && $0.height > 0 &&
                    [$0.minX, $0.minY, $0.maxX, $0.maxY].allSatisfy(\.isFinite) }
        } ?? false
        return !validLines && block.text.count >= 6 && block.box.width >= 2 && block.box.height >= 2
    }

    static func verticalColumns(_ detected: [CGRect], cropSize: CGSize, rightToLeft: Bool) -> [CGRect] {
        guard detected.count <= 128, detected.allSatisfy({ rect in
            [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite) &&
                rect.width >= 2 && rect.height >= 2 && rect.minX >= 0 && rect.minY >= 0 &&
                rect.maxX <= cropSize.width && rect.maxY <= cropSize.height
        }), MangaOCRLineLayout.voteOrientation(detected) == true else { return [] }
        let body = MangaOCRLineLayout.nonRubyIndices(detected, vertical: true, thinRatio: 0).map { detected[$0] }
        let lines = MangaOCRLineLayout.orderForReading(MangaOCRLineLayout.mergeFragments(body, vertical: true), vertical: true).map(\.integral)
        guard lines.count >= 2, lines.count <= 8,
              lines.allSatisfy({ $0.height >= $0.width * 1.5 && $0.width <= cropSize.width * 0.6 }),
              zip(lines, lines.dropFirst()).allSatisfy({ $0.0.minX >= $0.1.maxX }) else { return [] }
        return rightToLeft ? lines : lines.reversed()
    }

    static func detectLines(_ crop: CGImage) async throws -> [CGRect] {
        var configuration = MangaVisionOCRConfiguration()
        configuration.request = .documents
        let lines = try await MangaVisionOCREngine.recognizeLines(in: crop, configuration: configuration)
        return clippedVisionLines(lines.map(\.rect), cropSize: CGSize(width: crop.width, height: crop.height))
    }

    /// Local Vision can place edge glyph bounds fractionally outside its input image.
    static func clippedVisionLines(_ lines: [CGRect], cropSize: CGSize) -> [CGRect] {
        guard cropSize.width.isFinite, cropSize.height.isFinite, cropSize.width > 0, cropSize.height > 0 else { return [] }
        let bounds = CGRect(origin: .zero, size: cropSize)
        return lines.compactMap { rect in
            guard [rect.minX, rect.minY, rect.width, rect.height, rect.maxX, rect.maxY].allSatisfy(\.isFinite),
                  rect.width > 0, rect.height > 0 else { return nil }
            let clipped = rect.intersection(bounds)
            return clipped.isNull || clipped.width <= 0 || clipped.height <= 0 ? nil : clipped
        }
    }

    private struct ColumnRepairBudget {
        var detections = 0
        var requests = 0
    }

    static func refineColumns(_ image: CGImage, output: MangaOCRProviderOutput, rightToLeft: Bool,
        signaturePrefix: String, invalidResponse: any Error,
        checkpoint: @Sendable () async throws -> Void = {},
        onProgress: (@Sendable (MangaOCRPageResult, Int, Int) async throws -> Void)? = nil,
        detectLines: @Sendable (CGImage) async throws -> [CGRect],
        recognizeCrop: @Sendable (CGImage) async throws -> MangaOCRProviderOutput) async throws -> MangaOCRProviderOutput {
        var budget = ColumnRepairBudget()
        return try await refineColumns(image, output: output, rightToLeft: rightToLeft, budget: &budget,
            signaturePrefix: signaturePrefix, invalidResponse: invalidResponse,
            checkpoint: checkpoint, onProgress: onProgress, detectLines: detectLines, recognizeCrop: recognizeCrop)
    }

    private static func refineColumns(_ image: CGImage, output: MangaOCRProviderOutput, rightToLeft: Bool,
        budget: inout ColumnRepairBudget, signaturePrefix: String, invalidResponse: any Error,
        checkpoint: @Sendable () async throws -> Void,
        onProgress: (@Sendable (MangaOCRPageResult, Int, Int) async throws -> Void)?,
        detectLines: @Sendable (CGImage) async throws -> [CGRect],
        recognizeCrop: @Sendable (CGImage) async throws -> MangaOCRProviderOutput) async throws -> MangaOCRProviderOutput {
        var page = output.page
        var failures = output.regionFailures ?? []
        guard output.page.imageSize == CGSize(width: image.width, height: image.height) else {
            throw invalidResponse
        }
        let candidates = page.blocks.indices.filter { needsColumnDetection(page.blocks[$0]) }.sorted { lhs, rhs in
            let a = page.blocks[lhs], b = page.blocks[rhs]
            let left = a.box.width * CGFloat(a.text.count) / a.box.height
            let right = b.box.width * CGFloat(b.text.count) / b.box.height
            return left == right ? lhs < rhs : left > right
        }.prefix(max(0, 8 - budget.detections))
        guard !candidates.isEmpty else {
            try Task.checkCancellation()
            try await checkpoint()
            let total = max(1, page.blocks.count)
            try await onProgress?(page, total, total)
            try Task.checkCancellation()
            try await checkpoint()
            return output
        }
        var finished = Set(page.blocks.indices.filter { !needsColumnDetection(page.blocks[$0]) })
        for index in candidates {
            budget.detections += 1
            try Task.checkCancellation()
            try await checkpoint()
            let ready = page.blocks.indices.filter { finished.contains($0) }.map { page.blocks[$0] }
            try await onProgress?(.init(imageSize: page.imageSize, blocks: ready), finished.count, page.blocks.count)
            let parent = page.blocks[index]
            let cropBox = parent.box.integral
            var columns: [CGRect] = []
            do {
                guard cropBox.minX >= 0, cropBox.minY >= 0,
                      cropBox.maxX <= CGFloat(image.width), cropBox.maxY <= CGFloat(image.height),
                      let crop = image.cropping(to: cropBox) else { throw invalidResponse }
                let detected = try await detectLines(crop)
                columns = verticalColumns(detected, cropSize: CGSize(width: crop.width, height: crop.height),
                                          rightToLeft: rightToLeft)
            } catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                failures.append(.init(index: index + 1, box: parent.box, message: error.localizedDescription))
            }
            try Task.checkCancellation()
            try await checkpoint()
            // Repair atomically: never substitute a partially recognized mining sentence.
            guard !columns.isEmpty, budget.requests + columns.count <= 16 else {
                finished.insert(index)
                continue
            }
            budget.requests += columns.count
            var texts: [String] = []
            var columnFailures: [MangaOCRRegionFailure] = []
            for column in columns {
                try Task.checkCancellation()
                try await checkpoint()
                try await onProgress?(.init(imageSize: page.imageSize, blocks: ready), finished.count, page.blocks.count)
                try Task.checkCancellation()
                do {
                    let absolute = column.offsetBy(dx: cropBox.minX, dy: cropBox.minY)
                    guard let columnImage = image.cropping(to: absolute) else { throw invalidResponse }
                    let recognized = try await recognizeCrop(columnImage)
                    try Task.checkCancellation()
                    guard recognized.page.imageSize == CGSize(width: columnImage.width, height: columnImage.height),
                          recognized.metadata.signature == output.metadata.signature,
                          recognized.metadata.device == output.metadata.device,
                          let block = mergedBlock(recognized.page.blocks,
                            region: .init(rect: column, score: parent.score, classID: 2, insideBubble: parent.insideBubble),
                            box: column, offset: column.origin, rightToLeft: rightToLeft),
                          hasRecognizableText(block.text) else { throw invalidResponse }
                    texts.append(block.text)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    try Task.checkCancellation()
                    columnFailures.append(.init(index: index + 1,
                        box: column.offsetBy(dx: cropBox.minX, dy: cropBox.minY), message: error.localizedDescription))
                }
                try await checkpoint()
            }
            if columnFailures.isEmpty {
                var repaired = parent
                repaired.isVertical = true
                repaired.text = texts.joined()
                repaired.lineTexts = texts
                repaired.lineBoxes = columns.map { $0.offsetBy(dx: cropBox.minX, dy: cropBox.minY) }
                page.blocks[index] = repaired
            } else { failures += columnFailures }
            finished.insert(index)
        }
        try Task.checkCancellation()
        try await checkpoint()
        try await onProgress?(page, page.blocks.count, page.blocks.count)
        try Task.checkCancellation()
        try await checkpoint()
        let metadata = output.metadata
        return .init(page: page, metadata: .init(signature: signaturePrefix + metadata.signature,
            pipeline: metadata.pipeline + "; bounded original-pixel vertical column repair",
            device: metadata.device, fallback: metadata.fallback, inputTransform: metadata.inputTransform,
            processedSize: metadata.processedSize, maxPixels: metadata.maxPixels, attention: metadata.attention),
            regionFailures: failures.isEmpty ? nil : failures)
    }

}
