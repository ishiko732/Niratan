// test-skip: Invoked by script/compare_manga_ocr.sh --test with ProviderTests.
import CoreGraphics
import Foundation

private actor OXRColumnCalls {
    var requests = 0
    var progress: [Int] = []
    func count() { requests += 1 }
    func record(_ completed: Int) { progress.append(completed) }
}

private enum OXRProgressFailure: Error { case stale }

enum OXRColumnTests {
    static func run() async throws {
        let context = CGContext(data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 1200,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
        let image = context.makeImage()!
        let metadata = MangaOCRProviderMetadata(signature: "oxr-raw", pipeline: "OXR test", device: "server", fallback: nil)
        let parent = MangaOCRBlock(box: CGRect(x: 50, y: 40, width: 150, height: 160), isVertical: false,
            text: "木村風太大好物を食べるそんな時は巻き戻し")
        let raw = MangaOCRProviderOutput(page: .init(imageSize: CGSize(width: 300, height: 300), blocks: [parent]), metadata: metadata)
        let columns = [CGRect(x: 100, y: 5, width: 20, height: 120), CGRect(x: 70, y: 5, width: 20, height: 110),
                       CGRect(x: 40, y: 5, width: 20, height: 100), CGRect(x: 121, y: 5, width: 7, height: 90)]
        let edgeLines = MangaOCRColumnRefinement.clippedVisionLines([
            CGRect(x: 98, y: -0.000001, width: 56, height: 267),
            CGRect(x: 3, y: -0.4152, width: 33, height: 241),
            CGRect(x: 50, y: 0, width: 34, height: 324),
            CGRect(x: 180, y: 0, width: 10, height: 30),
            CGRect(x: CGFloat.nan, y: 0, width: 10, height: 30)
        ], cropSize: CGSize(width: 174, height: 323))
        precondition(edgeLines.count == 3 && edgeLines.allSatisfy { $0.minY == 0 && $0.maxY <= 323 })
        precondition(MangaOCRColumnRefinement.verticalColumns(edgeLines, cropSize: CGSize(width: 174, height: 323), rightToLeft: true).count == 3)
        precondition(MangaOCRColumnRefinement.verticalColumns([CGRect(x: 3, y: -0.4152, width: 33, height: 241)],
            cropSize: CGSize(width: 174, height: 323), rightToLeft: true).isEmpty,
            "Only local Vision adaptation may clip; column inputs must remain strictly validated")
        @Sendable func recognize(_ crop: CGImage) async throws -> MangaOCRProviderOutput {
            let text: String
            switch crop.height { case 120: text = "木村風太"; case 110: text = "大好物を食べる。"; default: text = "そんな時は巻き戻し！" }
            return .init(page: .init(imageSize: CGSize(width: crop.width, height: crop.height), blocks: [
                .init(box: CGRect(x: 0, y: 0, width: crop.width, height: crop.height), isVertical: true, text: text)
            ]), metadata: metadata)
        }
        let events = OXRColumnCalls()
        let result = try await MangaOXRProvider.refineColumns(image, output: raw, rightToLeft: true,
            onProgress: { page, completed, total in
                precondition(page.imageSize == raw.page.imageSize && total == 1)
                if completed == 0 { precondition(page.blocks.isEmpty, "Unrefined parents must not become interactive") }
                await events.record(completed)
            }, detectLines: { _ in columns }, recognizeCrop: recognize)
        let block = result.page.blocks[0]
        precondition(block.box == parent.box && block.isVertical)
        precondition(block.lineBoxes == [CGRect(x: 150, y: 45, width: 20, height: 120),
            CGRect(x: 120, y: 45, width: 20, height: 110), CGRect(x: 90, y: 45, width: 20, height: 100)])
        precondition(block.lineTexts == ["木村風太", "大好物を食べる。", "そんな時は巻き戻し！"])
        precondition(block.text == block.lineTexts?.joined() && result.metadata.signature == "oxr-columns-v1-oxr-raw")
        let completedRegions = await events.progress
        precondition(completedRegions.first == 0 && completedRegions.last == 1 &&
                     zip(completedRegions, completedRegions.dropFirst()).allSatisfy { $0.0 <= $0.1 })
        let regions = MangaOCRRegionBuilder.regions(from: result.page, pageIndex: 0, idPrefix: "oxr")
        precondition(regions.first?.sentence == block.text)
        precondition(regions.first?.normalizedBounds.minX == 0.5)
        precondition(regions[0].normalizedBounds.maxY > regions[1].normalizedBounds.maxY,
                     "Characters in one vertical column must advance downward")
        let leftToRight = try await MangaOXRProvider.refineColumns(image, output: raw, rightToLeft: false,
            detectLines: { _ in columns }, recognizeCrop: recognize)
        precondition(leftToRight.page.blocks[0].lineTexts == ["そんな時は巻き戻し！", "大好物を食べる。", "木村風太"])
        let failed = try await MangaOXRProvider.refineColumns(image, output: raw, rightToLeft: true,
            detectLines: { _ in columns }, recognizeCrop: { crop in
                if crop.height == 110 { throw MangaOXRError.invalidResponse }
                return try await recognize(crop)
            })
        precondition(failed.page == raw.page && failed.regionFailures?.count == 1)
        do {
            _ = try await MangaOXRProvider.refineColumns(image, output: raw, rightToLeft: true,
                detectLines: { _ in columns }, recognizeCrop: { _ in throw CancellationError() })
            fatalError("OXR column cancellation must escape")
        } catch is CancellationError { }
        let pausedCalls = OXRColumnCalls()
        do {
            _ = try await MangaOXRProvider.refineColumns(image, output: raw, rightToLeft: true,
                onProgress: { page, _, _ in
                    precondition(page.blocks.isEmpty, "Pending parents must remain hidden during checkpoints")
                    if await pausedCalls.requests == 1 { throw CancellationError() }
                }, detectLines: { _ in columns }, recognizeCrop: { crop in
                    await pausedCalls.count()
                    return try await recognize(crop)
                })
            fatalError("Cancellation before the second column must stop later requests")
        } catch is CancellationError { }
        let pausedRequestCount = await pausedCalls.requests
        precondition(pausedRequestCount == 1)
        let staleCalls = OXRColumnCalls()
        do {
            _ = try await MangaOXRProvider.refineColumns(image, output: raw, rightToLeft: true,
                onProgress: { _, _, _ in
                    if await staleCalls.requests == 1 { throw OXRProgressFailure.stale }
                }, detectLines: { _ in columns }, recognizeCrop: { crop in
                    await staleCalls.count()
                    return try await recognize(crop)
                })
            fatalError("Freshness callback failures must escape column error handling")
        } catch OXRProgressFailure.stale { }
        let staleRequestCount = await staleCalls.requests
        precondition(staleRequestCount == 1)
        do {
            _ = try await MangaOXRProvider.refineColumns(image, output: raw, rightToLeft: true,
                onProgress: { _, _, _ in throw CancellationError() },
                detectLines: { _ in fatalError("Cancelled progress must stop detection") }, recognizeCrop: recognize)
            fatalError("OXR progress cancellation must escape")
        } catch is CancellationError { }
        let budget = OXRColumnCalls()
        let repeated = MangaOCRProviderOutput(page: .init(imageSize: raw.page.imageSize, blocks: Array(repeating: parent, count: 12)), metadata: metadata)
        _ = try await MangaOXRProvider.refineColumns(image, output: repeated, rightToLeft: true,
            detectLines: { _ in columns }, recognizeCrop: { crop in await budget.count(); return try await recognize(crop) })
        let requestCount = await budget.requests
        precondition(requestCount == 15, "Only complete parents may enter the 16-request page budget")

        let column = image.cropping(to: CGRect(x: 0, y: 0, width: 20, height: 120))!
        let paddedSize = try MangaOXRProvider.paddedColumnSize(width: 20, height: 120)
        precondition(paddedSize.width == 36 && paddedSize.height == 136)
        for (width, height) in [(Int.max, 1), (1, Int.max), (1, 40_000_000), (40_000_000, 1), (0, 120)] {
            do {
                _ = try MangaOXRProvider.paddedColumnSize(width: width, height: height)
                fatalError("Padding dimensions must be bounded before allocation")
            } catch MangaOXRError.invalidResponse { }
        }
        let padded = try MangaOXRProvider.paddedColumn(column)
        precondition(padded.width == 36 && padded.height == 136)
        let pixelFormat = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let background = CGContext(data: nil, width: 3, height: 3, bitsPerComponent: 8, bytesPerRow: 12,
            space: colorSpace, bitmapInfo: pixelFormat)!
        background.setFillColor(CGColor(gray: 0.4, alpha: 1))
        background.fill(CGRect(x: 0, y: 0, width: 3, height: 3))
        background.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        background.fill(CGRect(x: 1, y: 1, width: 1, height: 1))
        background.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        background.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        background.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        background.fill(CGRect(x: 2, y: 2, width: 1, height: 1))
        let colored = background.makeImage()!
        let extended = try MangaOXRProvider.paddedColumn(colored)
        precondition(extended.width == 19 && extended.height == 19)
        func pixels(_ image: CGImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            bytes.withUnsafeMutableBytes { buffer in
                let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: colorSpace, bitmapInfo: pixelFormat)!
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return bytes
        }
        let originalPixels = pixels(colored)
        let extendedPixels = pixels(extended)
        for y in 0..<19 {
            for x in 0..<19 {
                let sourceX = min(2, max(0, x - 8))
                let sourceY = min(2, max(0, y - 8))
                let sourceOffset = (sourceY * 3 + sourceX) * 4
                let outputOffset = (y * 19 + x) * 4
                precondition(Array(extendedPixels[outputOffset..<(outputOffset + 4)]) ==
                             Array(originalPixels[sourceOffset..<(sourceOffset + 4)]),
                             "Edge extension must preserve both the nonwhite border and source pixels")
            }
        }
        let paddedResult = MangaOCRProviderOutput(page: .init(imageSize: CGSize(width: 36, height: 136), blocks: [
            .init(box: CGRect(x: 7, y: 8, width: 22, height: 120), isVertical: false, text: "木村\n風太")
        ]), metadata: metadata)
        let mapped = try MangaOXRProvider.columnOutput(paddedResult, originalSize: CGSize(width: 20, height: 120))
        precondition(mapped.page.blocks[0].box == CGRect(x: 0, y: 0, width: 20, height: 120))
        precondition(mapped.page.blocks[0].text == "木村風太" && mapped.page.blocks[0].isVertical)
        let partial = MangaOCRProviderOutput(page: .init(imageSize: paddedResult.page.imageSize, blocks: [
            .init(box: CGRect(x: 8, y: 40, width: 20, height: 50), isVertical: true, text: "村風")
        ]), metadata: metadata)
        do {
            _ = try MangaOXRProvider.columnOutput(partial, originalSize: CGSize(width: 20, height: 120))
            fatalError("An incomplete middle fragment must not replace the parent")
        } catch MangaOXRError.invalidResponse { }
        let missingMiddle = MangaOCRProviderOutput(page: .init(imageSize: paddedResult.page.imageSize, blocks: [
            .init(box: CGRect(x: 8, y: 116, width: 20, height: 12), isVertical: true, text: "太"),
            .init(box: CGRect(x: 8, y: 8, width: 20, height: 12), isVertical: true, text: "木")
        ]), metadata: metadata)
        do {
            _ = try MangaOXRProvider.columnOutput(missingMiddle, originalSize: CGSize(width: 20, height: 120))
            fatalError("Top and bottom fragments must not hide missing middle text")
        } catch MangaOXRError.invalidResponse { }
        let splitComplete = MangaOCRProviderOutput(page: .init(imageSize: paddedResult.page.imageSize, blocks: [
            .init(box: CGRect(x: 8, y: 68, width: 20, height: 60), isVertical: true, text: "風太"),
            .init(box: CGRect(x: 8, y: 8, width: 20, height: 60), isVertical: true, text: "木村")
        ]), metadata: metadata)
        let mappedSplit = try MangaOXRProvider.columnOutput(splitComplete, originalSize: CGSize(width: 20, height: 120))
        precondition(mappedSplit.page.blocks.count == 2)
        let overlappingPartial = MangaOCRProviderOutput(page: .init(imageSize: paddedResult.page.imageSize, blocks: [
            .init(box: CGRect(x: 8, y: 8, width: 20, height: 50), isVertical: true, text: "木"),
            .init(box: CGRect(x: 8, y: 8, width: 20, height: 50), isVertical: true, text: "木"),
            .init(box: CGRect(x: 8, y: 118, width: 20, height: 10), isVertical: true, text: "太")
        ]), metadata: metadata)
        do {
            _ = try MangaOXRProvider.columnOutput(overlappingPartial, originalSize: CGSize(width: 20, height: 120))
            fatalError("Overlapping detections must not double-count coverage")
        } catch MangaOXRError.invalidResponse { }
        print("OXR: real column geometry, ruby exclusion, reading directions, atomic failure, budgets and padding mapping")
    }
}
