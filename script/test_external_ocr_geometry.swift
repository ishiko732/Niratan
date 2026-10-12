// test-sources: NativeMac/ExternalOCRCapture.swift
import Foundation

@main
private enum ExternalOCRGeometryTests {
    static func main() throws {
        let frame = CGRect(x: 100, y: 50, width: 640, height: 480)
        assert(ExternalOCRGeometry.appKitFrame(quartzFrame: frame, primaryDisplayHeight: 900)
               == CGRect(x: 100, y: 370, width: 640, height: 480))
        let negative = CGRect(x: -800, y: -500, width: 600, height: 400)
        assert(ExternalOCRGeometry.appKitFrame(quartzFrame: negative, primaryDisplayHeight: 900)
               == CGRect(x: -800, y: 1000, width: 600, height: 400))
        let below = CGRect(x: 300, y: 950, width: 600, height: 400)
        assert(ExternalOCRGeometry.appKitFrame(quartzFrame: below, primaryDisplayHeight: 900)
               == CGRect(x: 300, y: -450, width: 600, height: 400))
        let retina = try ExternalOCRGeometry.pixelSize(points: frame.size, scale: 2)
        assert(retina == CGSize(width: 1280, height: 960))
        let thumbnail = try ExternalOCRGeometry.pixelSize(points: frame.size, scale: 2, maximumDimension: 256)
        assert(thumbnail == CGSize(width: 256, height: 192))
        let aspect = try ExternalOCRGeometry.pixelSize(points: CGSize(width: 900, height: 1300), scale: 2, maximumDimension: 256)
        assert(aspect == CGSize(width: 178, height: 256))
        for (points, scale, maximum) in [(CGSize.zero, CGFloat(1), nil),
                                          (CGSize(width: 9000, height: 1), 1, nil),
                                          (CGSize(width: 7000, height: 7000), 1, nil),
                                          (frame.size, 0, nil),
                                          (frame.size, 1, 0),
                                          (CGSize(width: CGFloat.infinity, height: 100), 1, 256)] {
            do {
                _ = try ExternalOCRGeometry.pixelSize(points: points, scale: scale, maximumDimension: maximum)
                assertionFailure("Invalid dimensions accepted")
            } catch ExternalOCRCaptureError.invalidDimensions { }
        }
        print("External OCR geometry tests passed")
    }
}
