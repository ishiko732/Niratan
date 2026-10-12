import CoreGraphics
import Foundation

nonisolated enum ExternalOCRRegionGeometry {
    enum CropError: LocalizedError {
        case invalidRect
        var errorDescription: String? { String(localized: "Select a larger text area within the image.") }
    }

    static func normalizedRect(from dragStart: CGPoint, to dragEnd: CGPoint, imageRect: CGRect) -> CGRect? {
        guard finite(imageRect), imageRect.width > 0, imageRect.height > 0,
              dragStart.x.isFinite, dragStart.y.isFinite, dragEnd.x.isFinite, dragEnd.y.isFinite else { return nil }
        let selection = CGRect(x: min(dragStart.x, dragEnd.x), y: min(dragStart.y, dragEnd.y),
                               width: abs(dragEnd.x - dragStart.x), height: abs(dragEnd.y - dragStart.y))
            .intersection(imageRect)
        guard !selection.isNull, selection.width > 0, selection.height > 0 else { return nil }
        return CGRect(x: (selection.minX - imageRect.minX) / imageRect.width,
                      y: (selection.minY - imageRect.minY) / imageRect.height,
                      width: selection.width / imageRect.width, height: selection.height / imageRect.height)
    }

    static func crop(image: CGImage, screenFrame: CGRect, normalizedRect: CGRect, minimumPixels: Int = 8) throws -> (image: CGImage, screenFrame: CGRect) {
        guard finite(normalizedRect), finite(screenFrame), screenFrame.width > 0, screenFrame.height > 0,
              normalizedRect.width > 0, normalizedRect.height > 0,
              normalizedRect.minX >= 0, normalizedRect.minY >= 0,
              normalizedRect.maxX <= 1, normalizedRect.maxY <= 1 else { throw CropError.invalidRect }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let pixels = CGRect(x: normalizedRect.minX * width, y: normalizedRect.minY * height,
                            width: normalizedRect.width * width, height: normalizedRect.height * height)
            .integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard minimumPixels > 0, pixels.width >= CGFloat(minimumPixels), pixels.height >= CGFloat(minimumPixels), let cropped = image.cropping(to: pixels) else { throw CropError.invalidRect }
        // Capture pixels start at the top left; AppKit screen frames start at the bottom left.
        let frame = CGRect(x: screenFrame.minX + pixels.minX / width * screenFrame.width,
                           y: screenFrame.maxY - pixels.maxY / height * screenFrame.height,
                           width: pixels.width / width * screenFrame.width,
                           height: pixels.height / height * screenFrame.height)
        return (cropped, frame)
    }

    private static func finite(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite
    }
}
