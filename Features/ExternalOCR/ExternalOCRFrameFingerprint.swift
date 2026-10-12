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
