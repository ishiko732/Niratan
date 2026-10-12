// test-sources: Features/Manga/OCR/MangaOCRTypes.swift Features/ExternalOCR/ExternalOCRFrameFingerprint.swift
import CoreGraphics
import Foundation

@main struct SnapshotTests {
    static func make(_ shade: CGFloat, mark: Bool = false) -> CGImage {
        let context = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 256,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.setFillColor(gray: shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        if mark {
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 90, y: 90, width: 12, height: 12))
        }
        return context.makeImage()!
    }
    static func main() throws {
        let original = try ExternalOCRFrameFingerprint(image: make(1))
        let unchanged = try ExternalOCRFrameFingerprint(image: make(1))
        let noise = try ExternalOCRFrameFingerprint(image: make(0.98))
        let edited = try ExternalOCRFrameFingerprint(image: make(1, mark: true))
        let newPage = try ExternalOCRFrameFingerprint(image: make(0.4))
        precondition(!original.differs(from: unchanged))
        precondition(!original.differs(from: noise))
        precondition(original.differs(from: edited))
        precondition(original.differs(from: newPage))
        print("PASS: unchanged/noisy captures stay stable; edited content invalidates snapshots")
    }
}
