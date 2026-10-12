// test-skip: Run script/compare_manga_ocr.sh --test; requires the built ONNX Objective-C object and macOS framework.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

private actor Events {
    var ids: [MangaOCRProviderID] = []
    var entered = false
    func record(_ id: MangaOCRProviderID) { ids.append(id) }
    func enter() { entered = true }
}
private struct StubProvider: MangaOCRProvider {
    let id: MangaOCRProviderID
    var failure = false
    var delay: Duration = .zero
    var events: Events?
    func recognize(_ image: CGImage, language: MangaOCRLanguage, rightToLeft: Bool) async throws -> MangaOCRProviderOutput {
        await events?.enter()
        try await Task.sleep(for: delay)
        if failure { throw MangaOCREngineError.modelsMissing }
        return MangaOCRProviderOutput(page: .init(imageSize: CGSize(width: image.width, height: image.height), blocks: []),
            metadata: .init(signature: "fake", pipeline: "test", device: "none", fallback: nil))
    }
}
@main struct ProviderTests {
    static func check(_ condition: Bool) { precondition(condition) }
    static func expectThrows(_ body: () throws -> Void) {
        do { try body(); fatalError("Expected invalid input to fail") } catch { }
    }
    static func response(box: [Double] = [0, 0, 10, 10], text: String = "日本語", width: Int = 20,
        height: Int = 20, mode: String = "spotting", revision: String = String(repeating: "a", count: 40), empty: Bool = false,
        maxPixels: Int = 1_605_632, attention: String = "sdpa", inputTransform: String = "resize-v1",
        processedWidth: Int = 20, processedHeight: Int = 20, dtype: String = "float32") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["width": width, "height": height,
            "blocks": empty ? [] : [["box": box, "text": text, "isVertical": true]],
            "metadata": ["modelRevision": revision, "device": "cpu", "mode": mode, "dtype": dtype,
                "maxPixels": maxPixels, "attention": attention, "inputTransform": inputTransform,
                "processedSize": ["width": processedWidth, "height": processedHeight]]])
    }
    static func main() async throws {
        let defaults = UserDefaults(suiteName: "Niratan.PaddleEndpointTests.\(UUID().uuidString)")!
        defer { defaults.removeObject(forKey: MangaPaddleOCRSettings.defaultsKey) }
        check(MangaPaddleOCRSettings.serviceURL(defaults: defaults) == MangaPaddleOCRSettings.defaultServiceURL)
        defaults.set("http://192.168.1.20:19086", forKey: MangaPaddleOCRSettings.defaultsKey)
        check(MangaPaddleOCRSettings.serviceURL(defaults: defaults) == "http://192.168.1.20:19086")
        for (address, expected) in [
            ("http://127.0.0.1:19086", "http://127.0.0.1:19086/recognize"),
            (" http://192.168.1.20:19086/ ", "http://192.168.1.20:19086/recognize"),
            ("https://itx.example.com", "https://itx.example.com/recognize"),
            ("http://ishiko-itx.local:19086", "http://ishiko-itx.local:19086/recognize"),
            ("http://[fd00::1]:19086", "http://[fd00::1]:19086/recognize")
        ] {
            check(try MangaPaddleOCRSettings.recognitionURL(for: address).absoluteString == expected)
        }
        for address in ["", "itx:19086", "ftp://itx", "http:///", "http://user:pass@itx", "http://user@itx",
                        "http://itx/recognize", "http://itx/?token=secret", "http://itx/#fragment",
                        "http://itx:0", "http://itx:65536", "http://bad host", "http://itx/../"] {
            expectThrows { _ = try MangaPaddleOCRSettings.recognitionURL(for: address) }
        }
        let size = CGSize(width: 20, height: 20)
        let output = try MangaPaddleOCRProvider.decode(response(), imageSize: size)
        precondition(output.page.blocks.first?.text == "日本語")
        check(try MangaPaddleOCRProvider.decode(response(empty: true), imageSize: size).page.blocks.isEmpty)
        for data in [try response(box: [-1, 0, 10, 10]), try response(box: [0, 0, 21, 10]),
            try response(box: [0, 0, 0, 10]), try response(box: [0, 0, 10]), try response(width: 0),
            try response(height: 19), try response(text: "  \n"), try response(text: String(repeating: "語", count: 16_385)),
            try response(mode: "ocr"), try response(revision: "latest"), try response(revision: String(repeating: "z", count: 40)), Data("{".utf8)] {
            expectThrows { _ = try MangaPaddleOCRProvider.decode(data, imageSize: size) }
        }
        for data in [try response(maxPixels: 0), try response(maxPixels: -1), try response(maxPixels: 1_605_633),
            try response(maxPixels: 399), try response(processedWidth: 0), try response(processedHeight: 0),
            try response(processedWidth: -1), try response(processedWidth: Int.max, processedHeight: Int.max),
            try response(attention: "flash_attention"), try response(inputTransform: ""),
            try response(inputTransform: String(repeating: "x", count: 257))] {
            expectThrows { _ = try MangaPaddleOCRProvider.decode(data, imageSize: size) }
        }
        let budgetBoundary = try MangaPaddleOCRProvider.decode(response(maxPixels: 400), imageSize: size)
        precondition(budgetBoundary.metadata.maxPixels == 400)
        precondition(output.metadata.processedSize == size && output.metadata.attention == "sdpa")
        for variant in [try response(attention: "eager"), try response(inputTransform: "resize-v2"), try response(dtype: "float16"), try response(maxPixels: 400)] {
            let changed = try MangaPaddleOCRProvider.decode(variant, imageSize: size)
            precondition(changed.metadata.signature != output.metadata.signature)
        }
        var missingMetadata = try JSONSerialization.jsonObject(with: response()) as! [String: Any]
        var metadata = missingMetadata["metadata"] as! [String: Any]
        metadata.removeValue(forKey: "processedSize")
        missingMetadata["metadata"] = metadata
        expectThrows { _ = try MangaPaddleOCRProvider.decode(JSONSerialization.data(withJSONObject: missingMetadata), imageSize: size) }
        expectThrows { _ = try MangaOCRProviderImage.decode(Data()) }

        let context = CGContext(data: nil, width: 20, height: 12, bitsPerComponent: 8, bytesPerRow: 80,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 20, height: 12))
        context.setFillColor(CGColor(gray: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 8, height: 4))
        let image = context.makeImage()!
        do {
            _ = try await MangaPaddleOCRProvider(serviceURL: "invalid").recognize(image, language: .japanese, rightToLeft: true)
            fatalError("Invalid endpoint must fail before networking")
        } catch MangaPaddleOCRError.invalidServiceURL { }

        let png = try MangaOCRProviderImage.png(image)
        let normalized = try MangaOCRProviderImage.decode(png)
        let roundTrip = try MangaOCRProviderImage.decode(MangaOCRProviderImage.png(normalized))
        check(try MangaOCRProviderImage.pixelSHA256(normalized) == MangaOCRProviderImage.pixelSHA256(roundTrip))
        // A lossless TIFF tagged EXIF 6 must match the explicitly rotated, untagged pixels.
        let tiff = NSMutableData()
        let destination = CGImageDestinationCreateWithData(tiff, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        let oriented = try MangaOCRProviderImage.decode(tiff as Data)
        precondition(oriented.width == 12 && oriented.height == 20)
        let orientedAgain = try MangaOCRProviderImage.decode(MangaOCRProviderImage.png(oriented))
        check(try MangaOCRProviderImage.pixelSHA256(oriented) == MangaOCRProviderImage.pixelSHA256(orientedAgain))
        let runner = MangaOCRComparisonRunner(), events = Events()
        let report = try await runner.run(data: png, providers: [StubProvider(id: .mangaOCR, failure: true), StubProvider(id: .appleVision)],
            language: .japanese, rightToLeft: true) { await events.record($0.providerID) }
        precondition(report.runs.count == 2 && report.runs[0].error != nil && report.runs[1].output != nil)
        check(await events.ids == [.mangaOCR, .appleVision])
        let blockedMangaOCR = Events(), blockedCTC = Events(), allowedVision = Events()
        let english = try await runner.run(data: png, providers: [
            StubProvider(id: .mangaOCR, events: blockedMangaOCR),
            StubProvider(id: .mangaCTC, events: blockedCTC),
            StubProvider(id: .appleVision, events: allowedVision)], language: .english, rightToLeft: false) { _ in }
        precondition(english.runs.count == 3)
        precondition(english.runs[0].error != nil && english.runs[0].output == nil)
        precondition(english.runs[1].error != nil && english.runs[1].output == nil)
        precondition(english.runs[2].error == nil && english.runs[2].output != nil)
        check(await blockedMangaOCR.entered == false)
        check(await blockedCTC.entered == false)
        check(await allowedVision.entered)
        let delayedEvents = Events()

        let task = Task { try await runner.run(data: png, providers: [StubProvider(id: .mangaOCR, delay: .seconds(20), events: delayedEvents)],
            language: .japanese, rightToLeft: true) { await delayedEvents.record($0.providerID) } }
        while !(await delayedEvents.entered) { await Task.yield() }
        do {
            _ = try await runner.run(data: png, providers: [StubProvider(id: .appleVision)], language: .japanese, rightToLeft: true) { _ in }
            fatalError("Concurrent run accepted")
        } catch { precondition(error is MangaOCREngineError) }
        task.cancel()
        do { _ = try await task.value; fatalError("Cancelled run returned") } catch { precondition(error is CancellationError) }
        check(await delayedEvents.ids.isEmpty)
        _ = try await runner.run(data: png, providers: [StubProvider(id: .appleVision)], language: .japanese, rightToLeft: true) { _ in }
        print("PASS: normalization, Paddle response validation, failure isolation, cancellation and run exclusion")
    }
}
