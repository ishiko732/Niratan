// test-sources: Features/Manga/OCR/MangaOCRTypes.swift Features/ExternalOCR/ExternalOCRFrameFingerprint.swift
import CoreGraphics
import Foundation

extension ExternalOCRFrameFingerprint {
    init(testSamples: [UInt8]) { samples = testSamples }
}

@main
struct LocalizedChangeTests {
    static let size = 128

    static func frame(_ marks: [CGRect] = []) -> ExternalOCRFrameFingerprint {
        var pixels = [UInt8](repeating: 255, count: size * size)
        for y in 0..<size {
            for x in 0..<size where marks.contains(where: {
                $0.contains(CGPoint(x: Double(x) / Double(size), y: Double(y) / Double(size)))
            }) {
                pixels[y * size + x] = 0
            }
        }
        return ExternalOCRFrameFingerprint(testSamples: pixels)
    }

    static func main() throws {
        let baseline = frame()
        // Actual observed geometry: a narrow full-width bottom fade plus a separate tiny indicator.
        let bottom = CGRect(x: 0, y: 0.94, width: 1, height: 0.06)
        let corner = CGRect(x: 0.965, y: 0.04, width: 0.03, height: 0.02)
        let navigation = frame([bottom, corner])
        let masks = navigation.localizedChanges(from: baseline)!
        precondition(!masks.isEmpty)
        precondition(masks.contains { $0.minY >= 0.93 })
        precondition(masks.contains { $0.minX >= 0.93 && $0.maxY <= 0.1 })
        precondition(!masks.contains { $0.intersects(CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)) })
        precondition(masks.allSatisfy { $0.width == 1.0 / 32 && $0.height == 1.0 / 32 })
        precondition(baseline.localizedChanges(from: navigation) == masks)

        let textRegions = [CGRect(x: 0.25, y: 0.15, width: 0.06, height: 0.6),
                           CGRect(x: 0.65, y: 0.15, width: 0.06, height: 0.6)]
        let oldWords: [CGRect] = textRegions.flatMap { rect -> [CGRect] in (0..<8).map {
            CGRect(x: rect.minX, y: rect.minY + Double($0) * 0.07, width: 0.04, height: 0.02)
        } }
        let newWords = oldWords.map { $0.offsetBy(dx: 0, dy: 0.03) }
        let sparseOld = frame(oldWords), sparseNew = frame(newWords)
        precondition(sparseNew.localizedChanges(from: sparseOld) != nil)
        precondition(sparseNew.localizedChanges(from: sparseOld, textRegions: textRegions) == nil)
        precondition(sparseOld.localizedChanges(from: sparseNew, textRegions: textRegions) == nil)
        precondition(frame(oldWords + [bottom, corner]).localizedChanges(from: sparseOld, textRegions: textRegions) != nil)
        precondition(sparseOld.localizedChanges(from: frame(oldWords + [bottom, corner]), textRegions: textRegions) != nil)
        precondition(frame(Array(oldWords.dropFirst()) + [newWords[0]]).localizedChanges(from: sparseOld, textRegions: textRegions) != nil)
        let coveredWord = frame(oldWords + [textRegions[0]])
        precondition(coveredWord.localizedChanges(from: sparseOld, textRegions: textRegions) != nil)
        let duplicateRegions = textRegions + [textRegions[0].offsetBy(dx: 0.002, dy: 0)]
        precondition(coveredWord.localizedChanges(from: sparseOld, textRegions: duplicateRegions) != nil)
        // Failed/incomplete results do not supply a text baseline to the classifier.
        precondition(coveredWord.localizedChanges(from: sparseOld, textRegions: []) != nil)

        // A small edit in the body is localized, regardless of its location or application.
        let word = CGRect(x: 0.4, y: 0.45, width: 0.05, height: 0.05)
        let wordMasks = frame([word]).localizedChanges(from: baseline)!
        precondition(!wordMasks.isEmpty && wordMasks.allSatisfy { $0.intersects(word) })
        precondition(wordMasks.allSatisfy { $0.maxY < 0.6 })

        // Sparse text over many coarse tiles is a page change even with few changed pixels.
        let distributed = (0..<8).flatMap { row in
            (0..<8).map { column in
                CGRect(x: (Double(column * 16) + 4) / 128, y: (Double(row * 16) + 4) / 128,
                    width: 2.0 / 128, height: 2.0 / 128)
            }
        }
        precondition(frame(distributed).localizedChanges(from: baseline) == nil)
        precondition(frame([CGRect(x: 0, y: 0, width: 1, height: 0.2)]).localizedChanges(from: baseline) == nil)

        // A thin diagonal's envelope covers the entire page, but its masks never do.
        let diagonal = (0..<128).map {
            CGRect(x: Double($0) / 128, y: Double($0) / 128, width: 0.5 / 128, height: 0.5 / 128)
        }
        let diagonalMasks = frame(diagonal).localizedChanges(from: baseline)!
        precondition(diagonalMasks.count == 32)
        precondition(diagonalMasks.reduce(0) { $0 + $1.width * $1.height } == 1.0 / 32)
        precondition(!diagonalMasks.contains { $0.contains(CGPoint(x: 0.75, y: 0.25)) })

        // Compare against a fixed baseline: individually tiny drifts cannot accumulate unnoticed.
        var previous = baseline
        var final = baseline
        for count in 1...5 {
            final = frame((0..<count).map {
                CGRect(x: Double(40 + $0) / 128, y: 40.0 / 128, width: 0.5 / 128, height: 0.5 / 128)
            })
            precondition(final.localizedChanges(from: previous) == [])
            previous = final
        }
        precondition(!final.localizedChanges(from: baseline)!.isEmpty)
        precondition(baseline.localizedChanges(from: baseline) == [])
        let invalid = ExternalOCRFrameFingerprint(testSamples: [255])
        precondition(invalid.localizedChanges(from: baseline) == nil)
        precondition(baseline.localizedChanges(from: invalid) == nil)

        // The capture initializer must preserve top-left image coordinates.
        let provider = CGDataProvider(data: Data(navigation.samples) as CFData)!
        let image = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let captured = try ExternalOCRFrameFingerprint(image: image)
        precondition(captured.localizedChanges(from: baseline) == masks)
        print("PASS: localized masks, symmetric navigation geometry, body edits, distributed/page changes, diagonal and fixed baseline")
    }
}
