// test-sources: Features/ExternalOCR/ExternalOCRRegionGeometry.swift
import CoreGraphics
import Foundation

@main
struct ExternalOCRRegionTests {
    static func main() throws {
        let preview = CGRect(x: 100, y: 20, width: 400, height: 300)
        let reversed = ExternalOCRRegionGeometry.normalizedRect(from: CGPoint(x: 400, y: 260), to: CGPoint(x: 200, y: 80), imageRect: preview)!
        assert(reversed == CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.6))
        let clipped = ExternalOCRRegionGeometry.normalizedRect(from: CGPoint(x: 200, y: 80), to: CGPoint(x: 900, y: 600), imageRect: preview)!
        assert(clipped == CGRect(x: 0.25, y: 0.2, width: 0.75, height: 0.8))
        assert(ExternalOCRRegionGeometry.normalizedRect(from: .zero, to: CGPoint(x: 50, y: 10), imageRect: preview) == nil)
        assert(ExternalOCRRegionGeometry.normalizedRect(from: .zero, to: .zero, imageRect: preview) == nil)
        let context = CGContext(data: nil, width: 1600, height: 1200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        let screen = CGRect(x: -1200, y: -100, width: 800, height: 600)
        let result = try ExternalOCRRegionGeometry.crop(image: image, screenFrame: screen, normalizedRect: CGRect(x: 0.25, y: 0.1, width: 0.5, height: 0.25))
        assert(result.image.width == 800 && result.image.height == 300)
        assert(result.screenFrame == CGRect(x: -1000, y: 290, width: 400, height: 150))
        let fractional = try ExternalOCRRegionGeometry.crop(image: image, screenFrame: screen, normalizedRect: CGRect(x: 0.0001, y: 0.0001, width: 0.01, height: 0.01))
        assert(fractional.image.width == 17 && fractional.image.height == 13)
        assert(abs(fractional.screenFrame.maxY - screen.maxY) < 0.001)
        for rect in [CGRect(x: -0.1, y: 0, width: 0.5, height: 0.5), CGRect(x: 0.9, y: 0, width: 0.2, height: 0.5), CGRect(x: 0, y: 0, width: 0.001, height: 0.5), CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1), .zero] {
            do {
                _ = try ExternalOCRRegionGeometry.crop(image: image, screenFrame: screen, normalizedRect: rect)
                assertionFailure("Invalid or too small crop must be rejected")
            } catch ExternalOCRRegionGeometry.CropError.invalidRect { }
        }
        print("External OCR region geometry tests passed")
    }
}
