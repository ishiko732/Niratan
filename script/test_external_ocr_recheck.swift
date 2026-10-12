// test-sources: Features/Manga/OCR/MangaOCRTypes.swift Features/ExternalOCR/ExternalOCRPageEquivalence.swift Features/ExternalOCR/ExternalOCRFrameFingerprint.swift
import CoreGraphics
import Foundation

@main struct RecheckTests {
    @MainActor static func main() async throws {
        let first = MangaOCRBlock(box: CGRect(x: 20, y: 40, width: 30, height: 100), isVertical: true,
            text: "日本語", lineBoxes: [CGRect(x: 20, y: 40, width: 30, height: 100)], lineTexts: ["日本語"])
        let second = MangaOCRBlock(box: CGRect(x: 70, y: 40, width: 30, height: 100), isVertical: true, text: "漫画")
        let reference = MangaOCRPageResult(imageSize: CGSize(width: 200, height: 300), blocks: [first, second])
        func matches(_ candidate: MangaOCRPageResult, signature: String = "model-v1") -> Bool {
            ExternalOCRPageEquivalence.matches(reference: reference, signature: "model-v1",
                candidate: candidate, candidateSignature: signature)
        }
        func changed(_ edit: (inout MangaOCRPageResult) -> Void) -> MangaOCRPageResult {
            var candidate = reference
            edit(&candidate)
            return candidate
        }
        precondition(matches(reference))
        precondition(matches(changed { $0.blocks[0].box = $0.blocks[0].box.offsetBy(dx: 1, dy: -1)
            $0.blocks[0].lineBoxes![0] = $0.blocks[0].lineBoxes![0].offsetBy(dx: 1, dy: -1) }))
        precondition(matches(changed { $0.blocks[0].box = $0.blocks[0].box.offsetBy(dx: 2, dy: -2) }))
        precondition(!matches(changed { $0.blocks[0].text = "日本話" }))
        precondition(!matches(changed { $0.blocks.reverse() }))
        precondition(!matches(changed { $0.blocks[0].isVertical = false }))
        precondition(!matches(changed { $0.blocks[0].box = $0.blocks[0].box.offsetBy(dx: 2.01, dy: 0) }))
        precondition(!matches(changed { $0.blocks[0].lineBoxes![0] = $0.blocks[0].lineBoxes![0].offsetBy(dx: 3, dy: 0) }))
        precondition(!matches(changed { $0.blocks[0].lineBoxes = nil }))
        precondition(!matches(changed { $0.blocks[0].lineBoxes = [] }))
        precondition(!matches(changed { $0.blocks[0].lineTexts = ["日本話"] }))
        precondition(!matches(changed { $0.blocks[0].lineTexts = nil }))
        precondition(!matches(reference, signature: "model-v2"))
        precondition(!matches(changed { $0.imageSize.width += 1 }))
        precondition(!matches(changed { $0.blocks = [] }))
        precondition(!matches(changed { $0.blocks[0].box.origin.x = .nan }))
        precondition(!matches(changed { $0.blocks[0].box.size.width = -30 }))
        precondition(!matches(changed { $0.blocks[0].lineBoxes![0].size.height = 0 }))
        let empty = MangaOCRPageResult(imageSize: .zero, blocks: [])
        precondition(!ExternalOCRPageEquivalence.matches(reference: empty, signature: "v1", candidate: empty, candidateSignature: "v1"))
        var blank = reference
        blank.blocks[0].text = " \n"
        precondition(!ExternalOCRPageEquivalence.matches(reference: blank, signature: "v1", candidate: blank, candidateSignature: "v1"))
        var invalidSize = reference
        invalidSize.imageSize.width = .infinity
        precondition(!ExternalOCRPageEquivalence.matches(reference: invalidSize, signature: "v1", candidate: invalidSize, candidateSignature: "v1"))
        try await stableSnapshotChecks()
        print("PASS: same-provider text/layout recheck preserves unchanged pages and rejects changed or malformed output")
    }
    static func fingerprint(shade: CGFloat) throws -> ExternalOCRFrameFingerprint {
        let context = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 128,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.setFillColor(gray: shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        return try ExternalOCRFrameFingerprint(image: context.makeImage()!)
    }

    @MainActor static func stableSnapshotChecks() async throws {
        let white = try fingerprint(shade: 1)
        let black = try fingerprint(shade: 0)
        var revision = 0
        var calls = 0
        let fresh = try await ExternalOCRStableSnapshot.capture(revision: { revision }, sample: {
            calls += 1
            if calls == 1 {
                revision += 1
                return white
            }
            return black
        })
        precondition(calls == 2 && fresh?.revision == 1)
        precondition(fresh!.fingerprint.differs(from: white))
        precondition(!fresh!.fingerprint.differs(from: black))

        calls = 0
        let unstable = try await ExternalOCRStableSnapshot.capture(revision: { revision }, sample: {
            calls += 1
            revision += 1
            return white
        })
        precondition(unstable == nil && calls == 2)

        var pending: CheckedContinuation<ExternalOCRFrameFingerprint, Never>?
        let capture = Task { @MainActor in
            try await ExternalOCRStableSnapshot.capture(revision: { revision }, sample: {
                await withCheckedContinuation { pending = $0 }
            })
        }
        while pending == nil { await Task.yield() }
        capture.cancel()
        // The provider deliberately ignores cancellation and still delivers its result.
        pending!.resume(returning: white)
        do {
            _ = try await capture.value
            preconditionFailure("Cancelled capture published a provider result")
        } catch is CancellationError {
            // Expected even when the provider completes successfully after cancellation.
        }
        print("PASS: revision races recapture latest pixels; repeated races stop; late cancelled results are rejected")
    }
}
