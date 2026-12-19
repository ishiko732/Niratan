// test-skip: Invoked by script/compare_manga_ocr.sh --test with ProviderTests.
import CoreGraphics
import Foundation

private final class RegionAttempts: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func recognize(_ region: MangaDetectedTextRegion) throws -> MangaOCRBlock? {
        let number = lock.withLock { count += 1; return count }
        if number == 1 { throw MangaOCREngineError.inferenceFailed("Synthetic region failure") }
        return .init(box: region.rect, isVertical: true, text: "日本語")
    }
    var calls: Int { lock.withLock { count } }
}

enum RegionFailureTests {
    static func run() async throws {
        let size = CGSize(width: 120, height: 80)
        let regions = [CGRect(x: 10, y: 10, width: 30, height: 50), CGRect(x: 70, y: 10, width: 30, height: 50)]
            .map { MangaDetectedTextRegion(rect: $0, score: 1, classID: 1, insideBubble: true) }
        let context = CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 480,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let image = context.makeImage()!
        let local = MangaLocalOCREngine(), vision = MangaVisionOCREngine()
        for useVision in [false, true] {
            let attempts = RegionAttempts()
            let progress: @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void = { page, done, total in
                precondition(total == 2 && attempts.calls == done)
                precondition(page.blocks.count == (done == 2 ? 1 : 0))
                await Task.yield()
                precondition(attempts.calls == done, "Next region started before callback completed")
            }
            let result = if useVision {
                try await vision.recognizeCropsWithFailures(image, regions: regions, rightToLeft: true,
                    continueOnRegionFailure: true, onProgress: progress, recognizeRegion: { try attempts.recognize($0) })
            } else {
                try await local.recognizeRegions(imageSize: size, regions: regions, rightToLeft: true,
                    continueOnRegionFailure: true, onProgress: progress, recognizeRegion: { try attempts.recognize($0) })
            }
            precondition(attempts.calls == 2 && result.page.blocks.count == 1)
            precondition(result.failures.count == 1 && result.failures[0].index == 1 && result.failures[0].box == regions[1].rect)
            let strict = RegionAttempts()
            do {
                if useVision {
                    _ = try await vision.recognizeCropsWithFailures(image, regions: regions, rightToLeft: true,
                        continueOnRegionFailure: false, onProgress: { _, _, _ in }, recognizeRegion: { try strict.recognize($0) })
                } else {
                    _ = try await local.recognizeRegions(imageSize: size, regions: regions, rightToLeft: true,
                        continueOnRegionFailure: false, onProgress: { _, _, _ in }, recognizeRegion: { try strict.recognize($0) })
                }
                fatalError("Strict reader path swallowed recognition failure")
            } catch is MangaOCREngineError { }
            precondition(strict.calls == 1)
            let cancelled = RegionAttempts()
            do {
                let callback: @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void = { _, done, _ in
                    if done == 1 { throw CancellationError() }
                }
                if useVision {
                    _ = try await vision.recognizeCropsWithFailures(image, regions: regions, rightToLeft: true,
                        continueOnRegionFailure: true, onProgress: callback, recognizeRegion: { try cancelled.recognize($0) })
                } else {
                    _ = try await local.recognizeRegions(imageSize: size, regions: regions, rightToLeft: true,
                        continueOnRegionFailure: true, onProgress: callback, recognizeRegion: { try cancelled.recognize($0) })
                }
                fatalError("Progress cancellation was swallowed")
            } catch is CancellationError { }
            precondition(cancelled.calls == 1)
        }
        let output = MangaOCRProviderOutput(page: .init(imageSize: size, blocks: []),
            metadata: .init(signature: "test", pipeline: "test", device: "test", fallback: nil),
            regionFailures: [.init(index: 1, box: regions[1].rect, message: "failure")])
        let data = try JSONEncoder().encode(output)
        let decoded = try JSONDecoder().decode(MangaOCRProviderOutput.self, from: data)
        precondition(decoded.regionFailures == output.regionFailures)
        var legacy = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        legacy.removeValue(forKey: "regionFailures")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let decodedLegacy = try JSONDecoder().decode(MangaOCRProviderOutput.self, from: legacyData)
        precondition(decodedLegacy.regionFailures == nil)
    }
}
