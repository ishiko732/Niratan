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

    /// Small changes mask only occupied cells; broad or distributed changes invalidate the page.
    /// Bounds use a top-left origin normalized within the capture, independent of the source app.
    func localizedChanges(from other: Self, textRegions: [CGRect] = []) -> [CGRect]? {
        let size = 128
        guard samples.count == size * size, other.samples.count == samples.count else { return nil }
        var changed = 0
        var tiles = [Bool](repeating: false, count: 8 * 8)
        var cells = [Bool](repeating: false, count: 32 * 32)
        for index in samples.indices where abs(Int(samples[index]) - Int(other.samples[index])) > 16 {
            changed += 1
            let x = index % size, y = index / size
            tiles[(y / 16) * 8 + x / 16] = true
            cells[(y / 4) * 32 + x / 4] = true
        }
        guard changed >= 5 else { return [] }
        // Sparse pages can replace most of their text while changing very little of the whole image.
        var regions: [CGRect] = []
        for rect in textRegions where !rect.isEmpty && !rect.isInfinite && !rect.isNull {
            var merged = rect
            var index = 0
            while index < regions.count {
                let other = regions[index]
                let intersection = merged.intersection(other)
                if !intersection.isNull, intersection.width * intersection.height > 0.5 * min(merged.width * merged.height, other.width * other.height) {
                    merged = merged.union(regions.remove(at: index))
                    index = 0
                } else { index += 1 }
            }
            regions.append(merged)
        }
        var changedRegions = 0
        var sampledRegions = 0
        for region in regions {
            let clipped = region.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !clipped.isNull, !clipped.isEmpty else { continue }
            var ink = 0
            var changedInk = 0
            for y in max(0, Int(floor(clipped.minY * 128)))..<min(128, Int(ceil(clipped.maxY * 128))) {
                for x in max(0, Int(floor(clipped.minX * 128)))..<min(128, Int(ceil(clipped.maxX * 128))) {
                    let index = y * size + x
                    if min(samples[index], other.samples[index]) < 200 {
                        ink += 1
                        if abs(Int(samples[index]) - Int(other.samples[index])) > 32 { changedInk += 1 }
                    }
                }
            }
            sampledRegions += 1
            if ink >= 8, changedInk >= 8, Double(changedInk) / Double(ink) > 0.4 { changedRegions += 1 }
        }
        if sampledRegions > 0, changedRegions * 2 > sampledRegions { return nil }
        guard Double(changed) / Double(size * size) <= 0.12,
              Double(tiles.filter { $0 }.count) / Double(tiles.count) <= 0.35 else { return nil }
        return cells.indices.compactMap { index in
            guard cells[index] else { return nil }
            return CGRect(x: Double(index % 32) / 32, y: Double(index / 32) / 32,
                width: 1.0 / 32, height: 1.0 / 32)
        }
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
