// test-skip: Invoked by script/compare_manga_ocr.sh --test with ProviderTests.
import CoreGraphics
import CoreText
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
        let colored = CGContext(data: nil, width: 67, height: 553, bitsPerComponent: 8, bytesPerRow: 268,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        colored.setFillColor(CGColor(gray: 0, alpha: 1))
        colored.fill(CGRect(x: 0, y: 0, width: 67, height: 553))
        colored.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        colored.fill(CGRect(x: 0, y: 0, width: 19, height: 23))
        colored.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        colored.fill(CGRect(x: 43, y: 517, width: 24, height: 36))
        colored.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        colored.fill(CGRect(x: 11, y: 131, width: 17, height: 41))
        let original = colored.makeImage()!
        let prepared = try MangaPaddleOCRProvider.prepareCrop(original)
        precondition(prepared.contentRect == CGRect(x: 30, y: 26, width: 67, height: 553))
        let extracted = try MangaOCRProviderImage.decode(MangaOCRProviderImage.png(prepared.image.cropping(to: prepared.contentRect)!))
        let originalHash = try MangaOCRProviderImage.pixelSHA256(original)
        let extractedHash = try MangaOCRProviderImage.pixelSHA256(extracted)
        precondition(originalHash == extractedHash, "White margin must preserve pixel placement and orientation")
        let bytes = prepared.image.dataProvider!.data! as Data
        for (x, y) in [(0, 0), (127, 604), (29, 200), (97, 200), (60, 25), (60, 579)] {
            let offset = y * prepared.image.bytesPerRow + x * 4
            precondition(bytes[offset] == 255 && bytes[offset + 1] == 255 && bytes[offset + 2] == 255,
                         "Margins must be white without source pixels leaking into them")
        }

        let narrow = try MangaPaddleOCRProvider.cropCanvas(sourceSize: CGSize(width: 66, height: 553))
        precondition(narrow.size == CGSize(width: 128, height: 605))
        precondition(narrow.contentRect == CGRect(x: 31, y: 26, width: 66, height: 553))
        let horizontal = try MangaPaddleOCRProvider.cropCanvas(sourceSize: CGSize(width: 553, height: 66))
        precondition(horizontal.size == CGSize(width: 605, height: 128) && horizontal.contentRect.origin == CGPoint(x: 26, y: 31))
        let normal = try MangaPaddleOCRProvider.cropCanvas(sourceSize: CGSize(width: 100, height: 80))
        precondition(normal.size == CGSize(width: 100, height: 80) && normal.contentRect.origin == .zero)
        do {
            _ = try MangaPaddleOCRProvider.cropCanvas(sourceSize: CGSize(width: 8192, height: 66))
            fatalError("Oversized padded canvas accepted")
        } catch MangaOCREngineError.imageUnavailable { }
        let restored = try MangaPaddleOCRProvider.removeMargin(.init(imageSize: narrow.size, blocks: [
            .init(box: CGRect(x: 20, y: 20, width: 90, height: 580), isVertical: true, text: "日本",
                  lineBoxes: [CGRect(x: 25, y: 40, width: 20, height: 20), CGRect(x: 0, y: 0, width: 10, height: 10)],
                  lineTexts: ["日", "本"]),
            .init(box: CGRect(x: 0, y: 0, width: 10, height: 10), isVertical: false, text: "padding")
        ]), contentRect: narrow.contentRect)
        precondition(restored.imageSize == CGSize(width: 66, height: 553) && restored.blocks.count == 1)
        precondition(restored.blocks[0].box == CGRect(x: 0, y: 0, width: 66, height: 553))
        precondition(restored.blocks[0].lineBoxes == [CGRect(x: 0, y: 14, width: 14, height: 20)])
        precondition(restored.blocks[0].text == "日" && restored.blocks[0].lineTexts == ["日"])
        let tallContext = CGContext(data: nil, width: 160, height: 500, bitsPerComponent: 8, bytesPerRow: 640,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let vertical = try await MangaPaddleOCRProvider.recognizeDetected(tallContext.makeImage()!, regions: [
            .init(rect: CGRect(x: 50, y: 30, width: 30, height: 400), score: 0, classID: 2, insideBubble: false)
        ], detectorSignature: "paragraph", rightToLeft: true, recognizeCrop: { canvas in
            precondition(canvas.width == 128 && canvas.height == 460)
            return .init(page: .init(imageSize: CGSize(width: canvas.width, height: canvas.height), blocks: [
                .init(box: CGRect(x: 49, y: 36, width: 30, height: 25), isVertical: false, text: "日"),
                .init(box: CGRect(x: 49, y: 76, width: 30, height: 25), isVertical: false, text: "本")
            ]), metadata: .init(signature: "single-character-chunks", pipeline: "stub", device: "test", fallback: nil))
        }, onProgress: { _, _, _ in })
        precondition(vertical.page.blocks.count == 1 && vertical.page.blocks[0].isVertical)
        precondition(vertical.page.blocks[0].text == "日本")
        precondition(vertical.page.blocks[0].lineBoxes == [CGRect(x: 50, y: 36, width: 30, height: 25), CGRect(x: 50, y: 76, width: 30, height: 25)])

        let paragraphs = MangaPaddleOCRProvider.paragraphRegions([
            [.init(text: "日本語", rect: CGRect(x: 70, y: 10, width: 10, height: 50), confidence: 1),
             .init(text: "を勉強する", rect: CGRect(x: 50, y: 10, width: 10, height: 60), confidence: 1)],
            [.init(text: "、", rect: CGRect(x: 90, y: 5, width: 10, height: 10), confidence: 1)]
        ], imageSize: CGSize(width: 120, height: 80))
        precondition(paragraphs.count == 1 && paragraphs[0].rect == CGRect(x: 50, y: 10, width: 30, height: 60))

        for text in ["", " ", "、", "。！？", "…", "「」", "−", "★"] {
            precondition(!MangaPaddleOCRProvider.hasRecognizableText(text))
        }
        for text in ["日本語", "ひらがな", "カタカナ", "ー", "１２３", "0", "English!", "「漫画」"] {
            precondition(MangaPaddleOCRProvider.hasRecognizableText(text))
        }
        let textContext = CGContext(data: nil, width: 600, height: 160, bitsPerComponent: 8, bytesPerRow: 2400,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        textContext.setFillColor(CGColor(gray: 1, alpha: 1))
        textContext.fill(CGRect(x: 0, y: 0, width: 600, height: 160))
        textContext.textPosition = CGPoint(x: 20, y: 60)
        let font = CTFontCreateWithName("Helvetica" as CFString, 36, nil)
        let text = NSAttributedString(string: "Japanese Language", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)])
        CTLineDraw(CTLineCreateWithAttributedString(text), textContext)
        let missingDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        precondition(!FileManager.default.fileExists(atPath: missingDirectory.path))
        let noModels = MangaOCRProviders.provider(.paddleVL, modelDirectory: missingDirectory)
        let detected = CropCalls()
        do {
            _ = try await noModels.recognize(textContext.makeImage()!, language: .english, rightToLeft: false,
                onProgress: { _, done, total in
                    precondition(done == 0 && total > 0)
                    await detected.record(total)
                    throw CancellationError() // Stop before any screenshot upload.
                })
            fatalError("Expected pre-upload cancellation")
        } catch is CancellationError { }
        let detections = await detected.progress
        precondition(detections.count == 1 && detections[0] > 0)
        precondition(!FileManager.default.fileExists(atPath: missingDirectory.path))
        func body(_ code: String) -> Data { Data("{\"error\":\"\(code)\"}".utf8) }
        if case .incompleteOutput(status: 502) = MangaPaddleOCRProvider.serviceError(status: 502, body: body("invalid_or_incomplete_model_output")) {} else { fatalError("Lost incomplete-output diagnosis") }
        if case .outputTooLarge(status: 502) = MangaPaddleOCRProvider.serviceError(status: 502, body: body("output_too_large")) {} else { fatalError("Lost output limit diagnosis") }
        if case .inferenceUnavailable(status: 503) = MangaPaddleOCRProvider.serviceError(status: 503, body: body("inference_unavailable")) {} else { fatalError("Lost inference-unavailable diagnosis") }
        for data in [body("/private/secret"), Data("invalid".utf8), Data(repeating: 65, count: 4097)] {
            let error = MangaPaddleOCRProvider.serviceError(status: 500, body: data)
            if case .serviceError(status: 500) = error {} else { fatalError("Unknown body should be sanitized") }
            precondition(!(error.errorDescription ?? "").contains("/private/secret"))
        }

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
