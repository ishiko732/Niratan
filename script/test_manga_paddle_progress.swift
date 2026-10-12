// test-skip: Invoked by script/compare_manga_ocr.sh --test with ProviderTests.
import CoreGraphics
import Foundation

private actor CropCalls {
    var calls = 0
    var sizes: [CGSize] = []
    var progress: [Int] = []
    func crop(_ image: CGImage) -> MangaOCRProviderOutput {
        calls += 1
        sizes.append(CGSize(width: image.width, height: image.height))
        let lines = [MangaOCRBlock(box: CGRect(x: 5, y: 5, width: 20, height: 6), isVertical: false, text: "日本語"),
                     MangaOCRBlock(box: CGRect(x: 5, y: 14, width: 20, height: 6), isVertical: false, text: "を勉強する")]
        return MangaOCRProviderOutput(page: .init(imageSize: CGSize(width: image.width, height: image.height), blocks: lines),
            metadata: .init(signature: "fixed", pipeline: "stub", device: "test", fallback: nil, processedSize: CGSize(width: 1, height: 1)))
    }
    func record(_ value: Int) { progress.append(value) }
}

enum PaddleProgressTests {
    static func run() async throws {
        let context = CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 480,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let image = context.makeImage()!
        let regions = [CGRect(x: 10, y: 10, width: 30, height: 25), CGRect(x: 70, y: 10, width: 30, height: 25)]
            .map { MangaDetectedTextRegion(rect: $0, score: 0.9, classID: 1, insideBubble: true) }
        let calls = CropCalls()
        let result = try await MangaPaddleOCRProvider.recognizeDetected(image, regions: regions,
            detectorSignature: "detector", rightToLeft: true, recognizeCrop: { await calls.crop($0) },
            onProgress: { page, done, total in
                precondition(total == 2 && page.blocks.count == done)
                await calls.record(done)
            })
        let count = await calls.calls
        let progress = await calls.progress
        precondition(count == 2 && progress == [0, 1, 2])
        precondition(result.page.blocks.count == 2 && result.page.blocks[0].box.minX > result.page.blocks[1].box.minX)
        precondition(result.page.blocks.allSatisfy { $0.text == "日本語を勉強する" && $0.lineTexts == ["日本語", "を勉強する"] })
        precondition(result.page.blocks[0].lineBoxes?[0].minX == 71)
        precondition(result.metadata.processedSize == nil && result.metadata.signature.contains("detector-crops"))
        let empty = try await MangaPaddleOCRProvider.recognizeDetected(image, regions: [], detectorSignature: "detector",
            rightToLeft: true, recognizeCrop: { _ in fatalError("Empty detection must not upload") },
            onProgress: { page, done, total in precondition(page.blocks.isEmpty && done == 0 && total == 0) })
        precondition(empty.page.blocks.isEmpty && empty.metadata.device == "Remote inference not run")
        do {
            _ = try await MangaPaddleOCRProvider.recognizeDetected(image, regions: Array(repeating: regions[0], count: 129),
                detectorSignature: "detector", rightToLeft: true, recognizeCrop: { _ in fatalError("Too many regions") }, onProgress: { _, _, _ in })
            fatalError("Expected region count rejection")
        } catch MangaPaddleOCRError.invalidResponse { }
        do {
            _ = try await MangaPaddleOCRProvider.recognizeDetected(image, regions: regions, detectorSignature: "detector",
                rightToLeft: true, recognizeCrop: { _ in fatalError("Must check freshness before upload") },
                onProgress: { _, _, _ in throw CancellationError() })
            fatalError("Expected cancellation")
        } catch is CancellationError { }
        let cancelledAfterFirst = CropCalls()
        do {
            _ = try await MangaPaddleOCRProvider.recognizeDetected(image, regions: regions, detectorSignature: "detector",
                rightToLeft: true, recognizeCrop: { await cancelledAfterFirst.crop($0) },
                onProgress: { _, done, _ in
                    await cancelledAfterFirst.record(done)
                    if done == 1 { throw CancellationError() }
                })
            fatalError("Expected cancellation after first crop")
        } catch is CancellationError { }
        let cancelledCount = await cancelledAfterFirst.calls
        let cancelledProgress = await cancelledAfterFirst.progress
        precondition(cancelledCount == 1 && cancelledProgress == [0, 1])
    }
}
