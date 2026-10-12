import CoreGraphics
import Foundation

/// Conservative invalidation, not an OCR cache key. Compare identical-size thumbnail captures.
nonisolated struct ExternalOCRFrameFingerprint: Sendable {
    let samples: [UInt8]

    init(image: CGImage) throws {
        let size = 128
        var samples = [UInt8](repeating: 255, count: size * size)
        let success = samples.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: size, height: size,
                bitsPerComponent: 8, bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard success else { throw MangaOCREngineError.imageUnavailable }
        self.samples = samples
    }

    /// Verify the actual OCR input against a fresh capture at the same resolution.
    static func matches(input: CGImage, current: CGImage) throws -> Bool {
        guard input.width == current.width, input.height == current.height else { return false }
        let inputFingerprint = try Self(image: input)
        let currentFingerprint = try Self(image: current)
        return !inputFingerprint.differs(from: currentFingerprint)
    }

    struct Difference {
        let changedFraction: Double
        /// Top-left origin, normalized within the captured region.
        let normalizedBounds: CGRect?
    }

    func difference(from other: Self) -> Difference {
        let size = 128
        guard samples.count == size * size, other.samples.count == samples.count else {
            return Difference(changedFraction: 1, normalizedBounds: nil)
        }
        var count = 0
        var left = size, top = size, right = 0, bottom = 0
        for index in samples.indices where abs(Int(samples[index]) - Int(other.samples[index])) > 16 {
            count += 1
            let x = index % size, y = index / size
            left = min(left, x); top = min(top, y)
            right = max(right, x + 1); bottom = max(bottom, y + 1)
        }
        let bounds = count == 0 ? nil : CGRect(x: Double(left) / Double(size), y: Double(top) / Double(size),
            width: Double(right - left) / Double(size), height: Double(bottom - top) / Double(size))
        return Difference(changedFraction: Double(count) / Double(size * size), normalizedBounds: bounds)
    }

    /// Only classify a small, wide change at the actual window bottom against a fixed accepted page.
    // shortcut: an initial capture containing controls may stay paused; a text-only region avoids that ambiguity.
    func looksLikeBottomOverlay(comparedTo reference: Self, region: CGRect? = nil) -> Bool {
        let region = region ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        guard [region.minX, region.minY, region.width, region.height].allSatisfy({ $0.isFinite }),
              region.width > 0, region.height > 0, region.minX >= 0, region.minY >= 0,
              region.maxX <= 1, region.maxY <= 1 else { return false }
        let change = difference(from: reference)
        guard change.changedFraction >= 5.0 / (128 * 128),
              change.changedFraction * Double(region.width * region.height) <= 0.08,
              let bounds = change.normalizedBounds else { return false }
        let windowBounds = CGRect(x: region.minX + bounds.minX * region.width,
            y: region.minY + bounds.minY * region.height,
            width: bounds.width * region.width, height: bounds.height * region.height)
        return windowBounds.minY >= 0.88 && windowBounds.width >= 0.25
    }

    func differs(from other: Self) -> Bool {
        guard samples.count == other.samples.count else { return true }
        // Ignore tiny rasterization noise, but hide the layer on even a small content change.
        var changed = 0
        for (left, right) in zip(samples, other.samples) where abs(Int(left) - Int(right)) > 16 {
            changed += 1
            if changed >= 5 { return true }
        }
        return false
    }
}

/// Retry a thumbnail once if another verification changed its reference while it was captured.
@MainActor
enum ExternalOCRStableSnapshot {
    struct Sample {
        let revision: Int
        let fingerprint: ExternalOCRFrameFingerprint
    }

    static func capture(revision: () -> Int,
                        sample: () async throws -> ExternalOCRFrameFingerprint) async throws -> Sample? {
        for _ in 0..<2 {
            let version = revision()
            let value = try await sample()
            try Task.checkCancellation()
            if version == revision() { return Sample(revision: version, fingerprint: value) }
        }
        return nil
    }
}
