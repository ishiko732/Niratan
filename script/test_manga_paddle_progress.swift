// test-skip: Invoked by script/compare_manga_ocr.sh --test with ProviderTests.
import CoreGraphics
import CoreText
import Foundation
import ImageIO

private actor CropCalls {
    var calls = 0
    func crop(_ image: CGImage) -> MangaOCRProviderOutput {
        calls += 1
        let lines = [MangaOCRBlock(box: CGRect(x: 5, y: 5, width: 20, height: 6), isVertical: false, text: "日本語"),
                     MangaOCRBlock(box: CGRect(x: 5, y: 14, width: 20, height: 6), isVertical: false, text: "を勉強する")]
        return MangaOCRProviderOutput(page: .init(imageSize: CGSize(width: image.width, height: image.height), blocks: lines),
            metadata: .init(signature: "fixed", pipeline: "stub", device: "test", fallback: nil, processedSize: CGSize(width: 1, height: 1)))
    }
}

private actor AreaCalls {
    var count = 0
    var progress: [Int] = []
    func next() -> Int { defer { count += 1 }; return count }
    func record(_ value: Int) { progress.append(value) }
}

enum PaddleProgressTests {
    static func run() async throws {
        // Clean local fixture: no overlay borders, private media or screenshot upload.
        let visionContext = CGContext(data: nil, width: 340, height: 360, bitsPerComponent: 8, bytesPerRow: 1360,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        visionContext.setFillColor(CGColor(gray: 1, alpha: 1))
        visionContext.fill(CGRect(x: 0, y: 0, width: 340, height: 360))
        func drawVertical(_ text: String, x: CGFloat, top: CGFloat, fontSize: CGFloat) {
            let font = CTFontCreateWithName("HiraginoSans-W3" as CFString, fontSize, nil)
            for (index, character) in text.enumerated() {
                visionContext.textPosition = CGPoint(x: x, y: 360 - top - fontSize - CGFloat(index) * fontSize)
                let attributed = NSAttributedString(string: String(character), attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)])
                CTLineDraw(CTLineCreateWithAttributedString(attributed), visionContext)
            }
        }
        drawVertical("あそこです！", x: 270, top: 40, fontSize: 36)
        drawVertical("反対側の", x: 200, top: 40, fontSize: 36)
        drawVertical("海の上！", x: 130, top: 40, fontSize: 36)
        drawVertical("ってことは", x: 60, top: 40, fontSize: 36)
        drawVertical("はんたいがわ", x: 238, top: 42, fontSize: 12)
        let visionFixture = visionContext.makeImage()!
        if let path = ProcessInfo.processInfo.environment["HOSHI_COLUMN_FIXTURE_PATH"] {
            try MangaOCRProviderImage.png(visionFixture).write(to: URL(fileURLWithPath: path))
        }
        let visionLines = try await MangaVisionOCREngine.recognizeLines(in: visionFixture, configuration: .init())
        let visionColumns = MangaPaddleOCRProvider.verticalColumns(visionLines.map(\.rect),
            cropSize: CGSize(width: 340, height: 360), rightToLeft: true)
        print("Local synthetic Vision columns: \(visionColumns.count); line geometry: \(visionLines.map(\.rect))")
        precondition(visionColumns.count >= 2, "Vision must actually return usable vertical columns on the clean fixture")
        precondition(visionColumns.allSatisfy { $0.width > 20 }, "Small ruby must not survive as a lookup column")
        let localGeometry = visionLines.map(\.rect)
        let fixtureMetadata = MangaOCRProviderMetadata(signature: "fixture-raw", pipeline: "test", device: "test", fallback: nil)
        let fixtureBox = CGRect(x: 0, y: 0, width: 340, height: 360)
        let fixtureWhole = MangaOCRProviderOutput(page: .init(imageSize: fixtureBox.size, blocks: [
            .init(box: fixtureBox, isVertical: false, text: "あそこです！反対側の海の上！ってことは")
        ]), metadata: fixtureMetadata)
        let fixtureRepair = try await MangaPaddleOCRProvider.refineColumns(visionFixture, output: fixtureWhole, rightToLeft: true,
            detectLines: { crop in
                precondition(crop.width == 340 && crop.height == 360)
                return localGeometry
            }, recognizeCrop: { crop in
                .init(page: .init(imageSize: CGSize(width: crop.width, height: crop.height), blocks: [
                    .init(box: CGRect(x: 0, y: 0, width: crop.width, height: crop.height), isVertical: true, text: "合成正文")
                ]), metadata: fixtureMetadata)
            })
        precondition(fixtureRepair.page.blocks[0].lineBoxes == visionColumns)
        precondition(fixtureRepair.page.blocks[0].box == fixtureBox && fixtureRepair.page.blocks[0].lineTexts?.count == 4)


        let columnContext = CGContext(data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 1200,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let columnImage = columnContext.makeImage()!
        let parent = MangaOCRBlock(box: CGRect(x: 50, y: 40, width: 150, height: 160),
            isVertical: false, text: "あそこです反対側海の上ってことはふりがな")
        let metadata = MangaOCRProviderMetadata(signature: "raw", pipeline: "test", device: "test", fallback: nil)
        let whole = MangaOCRProviderOutput(page: .init(imageSize: CGSize(width: 300, height: 300), blocks: [parent]), metadata: metadata)
        let detectedColumns = [CGRect(x: 100, y: 5, width: 20, height: 120),
            CGRect(x: 70, y: 5, width: 20, height: 100), CGRect(x: 40, y: 5, width: 20, height: 110),
            CGRect(x: 10, y: 5, width: 20, height: 120), CGRect(x: 121, y: 5, width: 7, height: 90)]
        precondition(MangaPaddleOCRProvider.needsColumnDetection(parent), "Square cross-column boxes must not require server isVertical")
        precondition(MangaPaddleOCRProvider.verticalColumns([CGRect(x: 0, y: 0, width: 20, height: 200)],
            cropSize: CGSize(width: 20, height: 200), rightToLeft: true).isEmpty)
        precondition(MangaPaddleOCRProvider.needsColumnDetection(.init(box: CGRect(x: 0, y: 0, width: 40, height: 200),
            isVertical: false, text: "漏れた六文字")), "Missing parent characters must not prevent local column detection")
        precondition(MangaPaddleOCRProvider.verticalColumns([CGRect(x: 0, y: 0, width: 100, height: 20),
            CGRect(x: 0, y: 30, width: 100, height: 20)], cropSize: CGSize(width: 150, height: 160), rightToLeft: true).isEmpty)
        let repaired = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: whole, rightToLeft: true,
            detectLines: { _ in detectedColumns }, recognizeCrop: { crop in
                let text: String
                switch crop.height { case 100: text = "反対側の"; case 110: text = "海の上!!"; default: text = "あそこです！" }
                return .init(page: .init(imageSize: CGSize(width: crop.width, height: crop.height), blocks: [
                    .init(box: CGRect(x: 0, y: 0, width: crop.width, height: crop.height), isVertical: true, text: text)
                ]), metadata: metadata)
            })
        precondition(repaired.page.blocks[0].box == parent.box)
        precondition(repaired.page.blocks[0].isVertical && repaired.page.blocks[0].lineBoxes?.count == 4)
        precondition(repaired.page.blocks[0].lineBoxes?[0] == CGRect(x: 150, y: 45, width: 20, height: 120))
        precondition(repaired.page.blocks[0].lineTexts?.joined() == repaired.page.blocks[0].text)
        precondition(repaired.page.blocks[0].text == "あそこです！反対側の海の上!!あそこです！")
        precondition(repaired.metadata.signature == "paddle-columns-v1-raw")
        let horizontal = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: whole, rightToLeft: true,
            detectLines: { _ in [CGRect(x: 0, y: 0, width: 100, height: 20), CGRect(x: 0, y: 30, width: 100, height: 20)] },
            recognizeCrop: { _ in fatalError("Horizontal geometry must not trigger remote repair") })
        precondition(horizontal.page == whole.page)
        let failedColumns = CropCalls()
        let failedRepair = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: whole, rightToLeft: true,
            detectLines: { _ in detectedColumns }, recognizeCrop: { crop in
                _ = await failedColumns.crop(crop)
                throw MangaPaddleOCRError.incompleteOutput(status: 502)
            })
        let failedColumnCount = await failedColumns.calls
        precondition(failedColumnCount == 4 && failedRepair.page == whole.page && failedRepair.regionFailures?.count == 4)
        do {
            _ = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: whole, rightToLeft: true,
                detectLines: { _ in detectedColumns }, recognizeCrop: { _ in throw CancellationError() })
            fatalError("Cancelled repair must not return a stale page")
        } catch is CancellationError { }
        let budgetCalls = CropCalls()
        let many = MangaOCRProviderOutput(page: .init(imageSize: whole.page.imageSize, blocks: Array(repeating: parent, count: 12)), metadata: metadata)
        _ = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: many, rightToLeft: true,
            detectLines: { _ in detectedColumns }, recognizeCrop: { crop in
                _ = await budgetCalls.crop(crop)
                throw MangaPaddleOCRError.incompleteOutput(status: 502)
            })
        let budgetCount = await budgetCalls.calls
        precondition(budgetCount == 16, "Extra requests must remain bounded across the entire page")

        let atomicBudget = CropCalls()
        _ = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: many, rightToLeft: true,
            detectLines: { _ in Array(detectedColumns.prefix(3)) }, recognizeCrop: { crop in
                _ = await atomicBudget.crop(crop)
                throw MangaPaddleOCRError.incompleteOutput(status: 502)
            })
        let atomicBudgetCount = await atomicBudget.calls
        precondition(atomicBudgetCount == 15, "Do not start a parent when all its columns cannot fit the remaining budget")
        let mixedCalls = CropCalls()
        let mixed = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: whole, rightToLeft: true,
            detectLines: { _ in detectedColumns }, recognizeCrop: { crop in
                _ = await mixedCalls.crop(crop)
                let count = await mixedCalls.calls
                if count == 1 { throw MangaPaddleOCRError.incompleteOutput(status: 502) }
                return .init(page: .init(imageSize: CGSize(width: crop.width, height: crop.height), blocks: [
                    .init(box: CGRect(x: 0, y: 0, width: crop.width, height: crop.height), isVertical: true, text: "成功")
                ]), metadata: metadata)
            })
        let mixedCount = await mixedCalls.calls
        precondition(mixedCount == 4 && mixed.page == whole.page && mixed.regionFailures?.count == 1)
        let mismatchRefinement = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: whole, rightToLeft: true,
            detectLines: { _ in detectedColumns }, recognizeCrop: { crop in
                .init(page: .init(imageSize: CGSize(width: crop.width, height: crop.height), blocks: [
                    .init(box: CGRect(x: 0, y: 0, width: crop.width, height: crop.height), isVertical: true, text: "成功")
                ]), metadata: .init(signature: "different-model", pipeline: "test", device: "test", fallback: nil))
            })
        precondition(mismatchRefinement.page == whole.page && mismatchRefinement.regionFailures?.count == 4)

        let staleColumns = CropCalls()
        do {
            _ = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: whole, rightToLeft: true,
                checkpoint: {
                    let count = await staleColumns.calls
                    if count > 0 { throw MangaPaddleOCRError.invalidResponse }
                }, detectLines: { _ in detectedColumns }, recognizeCrop: { crop in
                    _ = await staleColumns.crop(crop)
                    throw MangaPaddleOCRError.incompleteOutput(status: 502)
                })
            fatalError("A non-cancellation freshness error must escape region failure handling")
        } catch MangaPaddleOCRError.invalidResponse { }
        let staleRequestCount = await staleColumns.calls
        precondition(staleRequestCount == 1)
        let detectionCalls = CropCalls()
        _ = try await MangaPaddleOCRProvider.refineColumns(columnImage, output: many, rightToLeft: true,
            detectLines: { crop in
                _ = await detectionCalls.crop(crop)
                return []
            }, recognizeCrop: { _ in fatalError("No column evidence") })
        let detectionCount = await detectionCalls.calls
        precondition(detectionCount == 8)
        let reversedColumns = MangaPaddleOCRProvider.verticalColumns(detectedColumns,
            cropSize: CGSize(width: 150, height: 160), rightToLeft: false)
        precondition(reversedColumns.map(\.minX) == [10, 40, 70, 100])
        precondition(MangaPaddleOCRProvider.verticalColumns([CGRect(x: CGFloat.nan, y: 0, width: 20, height: 100)],
            cropSize: CGSize(width: 150, height: 160), rightToLeft: true).isEmpty)

        try await largeRegions()
    }

    static func largeRegions() async throws {
        func canvas(_ width: Int, _ height: Int) -> CGImage {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 80, y: 40, width: 500, height: 500))
            return context.makeImage()!
        }
        let metadata = MangaOCRProviderMetadata(signature: "raw", pipeline: "mock", device: "test", fallback: nil,
            inputTransform: "server-owned", maxPixels: 1_605_632, attention: "sdpa")
        @Sendable func output(_ image: CGImage, _ blocks: [MangaOCRBlock] = []) -> MangaOCRProviderOutput {
            .init(page: .init(imageSize: CGSize(width: image.width, height: image.height), blocks: blocks), metadata: metadata)
        }
        @Sendable func regions(_ image: CGImage) async throws -> [CGRect] {
            [CGRect(x: 100, y: 100, width: 100, height: 100),
             CGRect(x: max(220, image.width - 300), y: max(220, image.height - 300), width: 50, height: 50)]
        }
        func assertSafe(_ tiles: [CGRect], paragraphs: [CGRect], width: Int, height: Int) {
            precondition(!tiles.isEmpty && tiles.count <= 4)
            precondition(tiles.allSatisfy { $0 == $0.integral && $0.minX >= 0 && $0.minY >= 0 &&
                $0.maxX <= CGFloat(width) && $0.maxY <= CGFloat(height) && $0.width > 0 && $0.height > 0 })
            precondition(tiles.map(\.minX).min() == 0 && tiles.map(\.minY).min() == 0)
            precondition(tiles.map(\.maxX).max() == CGFloat(width) && tiles.map(\.maxY).max() == CGFloat(height))
            for box in paragraphs {
                for tile in tiles {
                    precondition(!(tile.minX > box.minX && tile.minX < box.maxX))
                    precondition(!(tile.maxX > box.minX && tile.maxX < box.maxX))
                    precondition(!(tile.minY > box.minY && tile.minY < box.maxY))
                    precondition(!(tile.maxY > box.minY && tile.maxY < box.maxY))
                }
                precondition(tiles.contains { $0.contains(box) }, "Every detected paragraph must remain complete in an area")
            }
        }
        for (width, height) in [(1844, 1381), (8000, 16000), (16000, 8000)] {
            let boxes = [CGRect(x: 100, y: 100, width: 100, height: 200),
                CGRect(x: width - 300, y: height - 300, width: 100, height: 200)]
            let plan = MangaPaddleOCRProvider.safeAreaPlan(width: width, height: height, paragraphs: boxes)
            precondition(plan.count == 4)
            assertSafe(plan, paragraphs: boxes.map { $0.insetBy(dx: -2, dy: -2) }, width: width, height: height)
        }
        let full = CGRect(x: 0, y: 0, width: 2000, height: 1600)
        for boxes in [[], [full], [CGRect(x: CGFloat.nan, y: 0, width: 20, height: 20)],
                      [CGRect(x: -1, y: 0, width: 20, height: 20)]] {
            precondition(MangaPaddleOCRProvider.safeAreaPlan(width: 2000, height: 1600, paragraphs: boxes) == [full])
        }
        let fullHeight = [CGRect(x: 200, y: 0, width: 200, height: 1600), CGRect(x: 1600, y: 0, width: 200, height: 1600)]
        let columnsOnly = MangaPaddleOCRProvider.safeAreaPlan(width: 2000, height: 1600, paragraphs: fullHeight)
        precondition(columnsOnly.count == 2 && columnsOnly.allSatisfy { $0.height == 1600 })
        assertSafe(columnsOnly, paragraphs: fullHeight, width: 2000, height: 1600)
        let fullWidth = [CGRect(x: 0, y: 200, width: 2000, height: 200), CGRect(x: 0, y: 1200, width: 2000, height: 200)]
        let rowsOnly = MangaPaddleOCRProvider.safeAreaPlan(width: 2000, height: 1600, paragraphs: fullWidth)
        precondition(rowsOnly.count == 2 && rowsOnly.allSatisfy { $0.width == 2000 })
        assertSafe(rowsOnly, paragraphs: fullWidth, width: 2000, height: 1600)
        // Fractional gaps narrower than integer overlap cannot be rounded through text.
        let narrow = [CGRect(x: 0, y: 0, width: 998.4, height: 1600),
                      CGRect(x: 1003.6, y: 0, width: 996.4, height: 1600)]
        precondition(MangaPaddleOCRProvider.safeAreaPlan(width: 2000, height: 1600, paragraphs: narrow) == [full])
        let smallPlan = MangaPaddleOCRProvider.safeAreaPlan(width: 500, height: 500, paragraphs: [CGRect(x: 50, y: 50, width: 20, height: 40)])
        precondition(smallPlan == [CGRect(x: 0, y: 0, width: 500, height: 500)])
        precondition(MangaOCRPageTiling.plan(width: 4000, height: 4000).count > 4, "Other providers retain the default tile budget")
        let image = canvas(1844, 1381)
        let geometry = try await regions(image)
        let tiles = MangaPaddleOCRProvider.safeAreaPlan(width: image.width, height: image.height, paragraphs: geometry)
        let order = MangaOCRReadingOrder.order(tiles, rightToLeft: true)
        let calls = AreaCalls()
        let recognized = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true, detectRegions: regions,
            recognizeTile: { crop in
                let index = await calls.next()
                let tile = tiles[order[index]]
                precondition(CGSize(width: crop.width, height: crop.height) == tile.size)
                let actual = try MangaOCRProviderImage.pixelSHA256(MangaOCRProviderImage.decode(MangaOCRProviderImage.png(crop)))
                let expected = try MangaOCRProviderImage.pixelSHA256(MangaOCRProviderImage.decode(MangaOCRProviderImage.png(image.cropping(to: tile)!)))
                precondition(actual == expected)
                return output(crop, [
                    .init(box: CGRect(x: 100, y: 100, width: 80, height: 100), isVertical: true, text: "日本語を読む",
                        lineBoxes: [CGRect(x: 150, y: 100, width: 30, height: 90), CGRect(x: 100, y: 100, width: 30, height: 100)],
                        lineTexts: ["日本語", "を読む"], score: 0.9, insideBubble: true),
                    .init(box: CGRect(x: 300, y: 300, width: 90, height: 50), isVertical: false, text: "別の原句")])
            }, onProgress: { page, done, total in
                if total == 0 { precondition(done == 0 && page.blocks.isEmpty); return }
                precondition(total == 4 && page.blocks.count == done * 2)
                let count = await calls.count
                precondition(count == done, "Checkpoint must complete before the next request")
                await calls.record(done)
            })
        let count = await calls.count
        let progress = await calls.progress
        precondition(count == 4 && progress == [0, 0, 1, 1, 2, 2, 3, 3, 4])
        precondition(recognized.page.imageSize == CGSize(width: 1844, height: 1381) && recognized.page.blocks.count == 8, "\(recognized.regionFailures ?? [])")
        for tile in tiles {
            let block = recognized.page.blocks.first { $0.box == CGRect(x: 100 + tile.minX, y: 100 + tile.minY, width: 80, height: 100) }!
            precondition(block.text == "日本語を読む" && block.lineTexts == ["日本語", "を読む"])
            precondition(block.lineBoxes == [CGRect(x: 150 + tile.minX, y: 100 + tile.minY, width: 30, height: 90),
                CGRect(x: 100 + tile.minX, y: 100 + tile.minY, width: 30, height: 100)])
            precondition(block.insideBubble && block.score == 0.9)
        }
        precondition(recognized.metadata.signature == "paddle-safe-areas-v2-raw" && recognized.metadata.processedSize == nil)

        let overlapImage = canvas(2000, 600)
        let overlapGeometry = try await regions(overlapImage)
        let overlapTiles = MangaPaddleOCRProvider.safeAreaPlan(width: 2000, height: 600, paragraphs: overlapGeometry)
        precondition(overlapTiles.count == 2)
        let overlapOrder = MangaOCRReadingOrder.order(overlapTiles, rightToLeft: false)
        let duplicates = AreaCalls()
        let deduped = try await MangaPaddleOCRProvider.recognizeLargeRegions(overlapImage, rightToLeft: false, detectRegions: regions,
            recognizeTile: { crop in
                let index = await duplicates.next()
                let tile = overlapTiles[overlapOrder[index]]
                let full = tile.minX > 0
                let blocks: [MangaOCRBlock] = [
                    .init(box: CGRect(x: 1000 - tile.minX, y: 50, width: full ? 48 : 46, height: 100),
                        isVertical: true, text: "同じ完全な原句", score: full ? 1 : 0),
                    .init(box: CGRect(x: 1000 - tile.minX, y: 250, width: 46, height: 100),
                        isVertical: true, text: full ? "原句の後半" : "原句の前半"),
                    .init(box: CGRect(x: 600, y: 400, width: 50, height: 100), isVertical: true, text: "同じ完全な原句")]
                return output(crop, blocks)
            }, onProgress: { _, _, _ in })
        precondition(deduped.page.blocks.count == 5)
        let complete = deduped.page.blocks.first { $0.box.minX == 1000 && $0.box.minY == 50 }!
        precondition(complete.box.width == 48 && complete.score == 1, "Prefer a parent clear of internal tile edges")
        precondition(deduped.page.blocks.contains { $0.text == "原句の前半" } && deduped.page.blocks.contains { $0.text == "原句の後半" },
            "Partial boundary sentences must not be stitched or discarded by overlap alone")

        let small = canvas(400, 300)
        let smallCalls = AreaCalls()
        _ = try await MangaPaddleOCRProvider.recognizeLargeRegions(small, rightToLeft: true, detectRegions: regions,
            recognizeTile: { crop in
                _ = await smallCalls.next()
                precondition(crop.width == 400 && crop.height == 300)
                return output(crop)
            }, onProgress: { _, _, total in precondition(total == 0 || total == 1) })
        let smallCallsCount = await smallCalls.count
        precondition(smallCallsCount == 1)

        let failures = AreaCalls()
        let recovered = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true, detectRegions: regions,
            recognizeTile: { crop in
                let index = await failures.next()
                if index == 0 { throw MangaPaddleOCRError.incompleteOutput(status: 502) }
                return output(crop, [.init(box: CGRect(x: 100, y: 100, width: 50, height: 100), isVertical: true, text: "成功")])
            }, onProgress: { _, _, _ in })
        let failuresCount = await failures.count
        precondition(failuresCount == 4)
        precondition(recovered.page.blocks.count == 3 && recovered.regionFailures?.count == 1 && recovered.regionFailures?.first?.index == 1)
        precondition(recovered.regionFailures?.first?.box == tiles[order[0]])
        for cancel in [false, true] {
            let stale = AreaCalls()
            do {
                _ = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true, detectRegions: regions,
                    recognizeTile: { crop in _ = await stale.next(); return output(crop) },
                    onProgress: { _, done, _ in
                        if done == 1 {
                            if cancel { throw CancellationError() }
                            throw MangaPaddleOCRError.invalidResponse
                        }
                    })
                fatalError("Freshness checkpoint errors must stop subsequent uploads")
            } catch is CancellationError { precondition(cancel) }
            catch MangaPaddleOCRError.invalidResponse { precondition(!cancel) }
            let staleCount = await stale.count
            precondition(staleCount == 1)
        }
        let invalid = AreaCalls()
        let rejected = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true, detectRegions: regions,
            recognizeTile: { crop in
                let index = await invalid.next()
                if index == 0 {
                    return output(crop, [.init(box: CGRect(x: 0, y: 0, width: crop.width + 1, height: 10), isVertical: true, text: "不正")])
                }
                let response = output(crop)
                if index == 2 { return .init(page: response.page, metadata: .init(signature: "other", pipeline: "mock", device: "test", fallback: nil)) }
                if index == 3 { return .init(page: .init(imageSize: CGSize(width: 1, height: 1), blocks: []), metadata: metadata) }
                return response
            }, onProgress: { _, _, _ in })
        let invalidCount = await invalid.count
        precondition(invalidCount == 4)
        precondition(rejected.regionFailures?.map(\.index) == [1, 3, 4])

        let allFailedCalls = AreaCalls()
        let allFailed = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true, detectRegions: regions,
            recognizeTile: { _ in
                _ = await allFailedCalls.next()
                throw MangaPaddleOCRError.incompleteOutput(status: 502)
            }, onProgress: { page, _, _ in precondition(page.blocks.isEmpty) })
        let allFailedCount = await allFailedCalls.count
        precondition(allFailedCount == 4 && allFailed.regionFailures?.map(\.index) == [1, 2, 3, 4])
        precondition(allFailed.metadata.device == "Remote device unknown")
        let failThenStale = AreaCalls()
        do {
            _ = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true, detectRegions: regions,
                recognizeTile: { _ in
                    _ = await failThenStale.next()
                    throw MangaPaddleOCRError.incompleteOutput(status: 502)
                }, onProgress: { _, done, _ in if done == 1 { throw MangaPaddleOCRError.invalidResponse } })
            fatalError("A failed tile must not swallow page invalidation")
        } catch MangaPaddleOCRError.invalidResponse { }
        let failThenStaleCount = await failThenStale.count
        precondition(failThenStaleCount == 1)
        do {
            _ = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true, detectRegions: regions,
                recognizeTile: { _ in throw CancellationError() }, onProgress: { _, _, _ in })
            fatalError("Transport cancellation must stop all remaining requests")
        } catch is CancellationError { }
        let malformedLines = try await MangaPaddleOCRProvider.recognizeLargeRegions(small, rightToLeft: true, detectRegions: regions,
            recognizeTile: { crop in output(crop, [
                .init(box: CGRect(x: 20, y: 20, width: 40, height: 80), isVertical: true, text: "正文",
                    lineBoxes: [CGRect(x: CGFloat.infinity, y: 20, width: 40, height: 80)], lineTexts: ["正文"])]) },
            onProgress: { _, _, _ in })
        precondition(malformedLines.page.blocks.isEmpty && malformedLines.regionFailures?.count == 1)

        for fails in [false, true] {
            let fallbackCalls = AreaCalls()
            _ = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true,
                detectRegions: { _ in
                    if fails { throw MangaOCREngineError.visionUnavailable }
                    return []
                }, recognizeTile: { crop in
                    _ = await fallbackCalls.next()
                    precondition(crop.width == image.width && crop.height == image.height)
                    return output(crop)
                }, onProgress: { _, _, total in precondition(total == 0 || total == 1) })
            let fallbackCount = await fallbackCalls.count
            precondition(fallbackCount == 1, "Missing paragraph geometry must use the whole image exactly once")
        }
        let detectionGate = AreaCalls()
        do {
            _ = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true,
                detectRegions: { _ in _ = await detectionGate.next(); return [] },
                recognizeTile: { _ in fatalError("Page invalidation after detection must prevent upload") },
                onProgress: { _, _, _ in
                    if await detectionGate.count > 0 { throw MangaPaddleOCRError.invalidResponse }
                })
            fatalError("Detection freshness checkpoint was swallowed")
        } catch MangaPaddleOCRError.invalidResponse { }
        do {
            _ = try await MangaPaddleOCRProvider.recognizeLargeRegions(image, rightToLeft: true,
                detectRegions: { _ in throw CancellationError() },
                recognizeTile: { _ in fatalError("Cancelled detection must prevent upload") }, onProgress: { _, _, _ in })
            fatalError("Detection cancellation was swallowed")
        } catch is CancellationError { }
        if let path = ProcessInfo.processInfo.environment["HOSHI_SAFE_AREA_FIXTURE_DIRECTORY"] {
            struct Truth: Decodable {
                struct Sentence: Decodable { let x: CGFloat; let y: CGFloat; let width: CGFloat; let height: CGFloat }
                let width: Int; let height: Int; let sentences: [Sentence]
            }
            let directory = URL(fileURLWithPath: path)
            let truth = try JSONDecoder().decode(Truth.self, from: Data(contentsOf: directory.appendingPathComponent("truth.json")))
            let source = CGImageSourceCreateWithURL(directory.appendingPathComponent("fixture.png") as CFURL, nil)!
            let clean = CGImageSourceCreateImageAtIndex(source, 0, nil)!
            precondition(clean.width == truth.width && clean.height == truth.height)
            let paragraphs = try await MangaPaddleOCRProvider.detectParagraphBounds(clean)
            let plan = MangaPaddleOCRProvider.safeAreaPlan(width: clean.width, height: clean.height, paragraphs: paragraphs)
            precondition(paragraphs.count >= 4, "Real Vision must detect all four clean fixture paragraphs")
            assertSafe(plan, paragraphs: paragraphs, width: clean.width, height: clean.height)
            let truthBoxes = truth.sentences.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
            assertSafe(plan, paragraphs: truthBoxes, width: clean.width, height: clean.height)
            print("Clean real Vision safe-area geometry: \(paragraphs.count) paragraphs; plan=\(plan); all \(truthBoxes.count) truth sentences remain whole; no HTTP")
        }

        let noModels = MangaOCRProviders.provider(.paddleVL, modelDirectory: URL(fileURLWithPath: "/does-not-exist"))
        do {
            _ = try await noModels.recognize(small, language: .japanese, rightToLeft: true,
                onProgress: { _, done, total in
                    precondition(done == 0 && total == 0)
                    throw CancellationError() // No screenshot upload, model download or local detection.
                })
            fatalError("Expected cancellation before upload")
        } catch is CancellationError { }
        print("Paddle large-area mock: 1844×1381 -> 4 requests; small image -> 1; failures continue and stale pages stop; no HTTP")
    }
}
