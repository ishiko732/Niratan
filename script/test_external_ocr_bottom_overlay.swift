// test-sources: Features/Manga/OCR/MangaOCRTypes.swift Features/ExternalOCR/ExternalOCRFrameFingerprint.swift
import CoreGraphics
import Foundation

@main
struct BottomOverlayTests {
    /// CGImage rows are deliberately asymmetric and written in top-left image coordinates.
    static func image(width: Int = 128, height: Int = 128, marks: [CGRect] = []) -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                if marks.contains(where: { $0.contains(CGPoint(x: Double(x) / Double(width), y: Double(y) / Double(height))) }) {
                    pixels[y * width + x] = 0
                }
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    static func fingerprint(_ marks: [CGRect] = [], width: Int = 128, height: Int = 128) throws -> ExternalOCRFrameFingerprint {
        try ExternalOCRFrameFingerprint(image: image(width: width, height: height, marks: marks))
    }

    static func main() throws {
        let blank = try fingerprint()
        let barBounds = CGRect(x: 0.15, y: 0.91, width: 0.7, height: 0.055)
        let bar = try fingerprint([barBounds])
        let diff = bar.difference(from: blank)
        precondition(diff.changedFraction > 0 && diff.changedFraction < 0.08)
        precondition(diff.normalizedBounds!.minY > 0.90 && diff.normalizedBounds!.maxY < 0.98)
        precondition(diff.normalizedBounds!.minX > 0.14 && diff.normalizedBounds!.maxX < 0.87)
        precondition(bar.looksLikeBottomOverlay(comparedTo: blank))
        precondition(blank.looksLikeBottomOverlay(comparedTo: bar))
        // Top/bottom orientation must not be inferred from symmetric images or flipped CGContext coordinates.
        let topBar = try fingerprint([CGRect(x: 0.15, y: 0.03, width: 0.7, height: 0.055)])
        precondition(topBar.difference(from: blank).normalizedBounds!.maxY < 0.1)
        precondition(!topBar.looksLikeBottomOverlay(comparedTo: blank))
        let bottomCharacter = try fingerprint([CGRect(x: 0.45, y: 0.92, width: 0.035, height: 0.05)])
        precondition(bottomCharacter.differs(from: blank))
        precondition(!bottomCharacter.looksLikeBottomOverlay(comparedTo: blank))
        let centerCharacter = try fingerprint([CGRect(x: 0.45, y: 0.45, width: 0.035, height: 0.05)])
        precondition(centerCharacter.differs(from: blank))
        precondition(!centerCharacter.looksLikeBottomOverlay(comparedTo: blank))
        let barAndPage = try fingerprint([barBounds, CGRect(x: 0.3, y: 0.3, width: 0.12, height: 0.15)])
        precondition(!barAndPage.looksLikeBottomOverlay(comparedTo: blank))
        let excessiveBottomChange = try fingerprint([CGRect(x: 0, y: 0.88, width: 1, height: 0.12)])
        precondition(!excessiveBottomChange.looksLikeBottomOverlay(comparedTo: blank))
        // The bottom of a cropped reading area is not necessarily the bottom of the window.
        precondition(!bar.looksLikeBottomOverlay(comparedTo: blank, region: CGRect(x: 0, y: 0, width: 1, height: 0.7)))
        precondition(bar.looksLikeBottomOverlay(comparedTo: blank, region: CGRect(x: 0.1, y: 0.5, width: 0.8, height: 0.5)))
        precondition(!bar.looksLikeBottomOverlay(comparedTo: blank, region: CGRect(x: 0, y: 0.5, width: 0.2, height: 0.5)))
        // Area limit is relative to the full window, not a tightly cropped bottom ROI.
        let tightBottomBar = try fingerprint([CGRect(x: 0.15, y: 0.76, width: 0.7, height: 0.15)])
        precondition(tightBottomBar.difference(from: blank).changedFraction > 0.08)
        precondition(!tightBottomBar.looksLikeBottomOverlay(comparedTo: blank))
        precondition(tightBottomBar.looksLikeBottomOverlay(comparedTo: blank,
            region: CGRect(x: 0.1, y: 0.6, width: 0.8, height: 0.4)))
        precondition(!tightBottomBar.looksLikeBottomOverlay(comparedTo: blank,
            region: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.4)))

        // Zero/no-change and invalid regions cannot be classified as navigation overlays.
        precondition(blank.difference(from: blank).changedFraction == 0)
        precondition(blank.difference(from: blank).normalizedBounds == nil)
        precondition(!blank.looksLikeBottomOverlay(comparedTo: blank))
        precondition(!bar.looksLikeBottomOverlay(comparedTo: blank, region: .zero))
        precondition(!bar.looksLikeBottomOverlay(comparedTo: blank, region: .null))
        precondition(!bar.looksLikeBottomOverlay(comparedTo: blank, region: .infinite))
        precondition(!bar.looksLikeBottomOverlay(comparedTo: blank, region: CGRect(x: 0, y: 0, width: 2, height: 1)))
        let onePixel = try fingerprint([CGRect(x: 64.0 / 128, y: 122.0 / 128, width: 0.5 / 128, height: 0.5 / 128)])
        precondition(onePixel.difference(from: blank).changedFraction == 1.0 / (128 * 128))
        precondition(!onePixel.differs(from: blank))
        precondition(!onePixel.looksLikeBottomOverlay(comparedTo: blank))
        // Fingerprints normalize arbitrary capture dimensions to the same 128x128 coordinate grid.
        let wideBlank = try fingerprint(width: 256, height: 128)
        let wideBar = try fingerprint([barBounds], width: 256, height: 128)
        precondition(wideBar.looksLikeBottomOverlay(comparedTo: wideBlank))
        print("PASS: top-left bounds, bottom-bar appearance/removal, text/page rejection, ROI mapping and empty/size cases")
    }
}
