// test-sources: Features/Manga/OCR/MangaOCRTypes.swift Features/ExternalOCR/ExternalOCRFrameFingerprint.swift Features/ExternalOCR/ExternalOCRFollowStability.swift Features/ExternalOCR/ExternalOCRFollowRunner.swift
import CoreGraphics
import Foundation

@MainActor
final class HeldWork {
    var started: [String] = []
    var published: [String] = []
    var active = 0
    var maximumActive = 0
    private var continuation: CheckedContinuation<Void, Never>?

    func run(_ name: String, key: ExternalOCRFollowRunner.Key, runner: ExternalOCRFollowRunner) async {
        started.append(name)
        active += 1
        maximumActive = max(maximumActive, active)
        await withCheckedContinuation { continuation = $0 }
        active -= 1
        if runner.isCurrent(key) { published.append(name) }
    }

    func finish() {
        let held = continuation!
        continuation = nil
        held.resume()
    }
}

@main
struct ExternalOCRFollowTests {
    static func image(_ shade: CGFloat, size: Int = 128) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.setFillColor(gray: shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()!
    }

    static func fingerprint(_ shade: CGFloat) throws -> ExternalOCRFrameFingerprint {
        try ExternalOCRFrameFingerprint(image: image(shade))
    }

    @MainActor
    static func waitUntil(_ predicate: () -> Bool) async {
        for _ in 0..<10_000 {
            if predicate() { return }
            await Task.yield()
        }
        preconditionFailure("asynchronous runner did not reach expected state")
    }

    @MainActor
    static func main() async throws {
        var stability = ExternalOCRFollowStability()
        let original = try fingerprint(1)
        let noise = try fingerprint(0.97)
        let drifted = try fingerprint(0.92)
        precondition(stability.observe(original, at: 0))
        let initialRevision = stability.revision
        precondition(stability.ready(at: 0.59) == nil)
        precondition(!stability.observe(noise, at: 0.3))
        // Each neighboring frame differs only slightly, but total drift exceeds the threshold.
        precondition(stability.observe(drifted, at: 0.55))
        precondition(stability.revision == initialRevision + 1)
        precondition(stability.ready(at: 0.7) == nil)
        precondition(stability.ready(at: 1.16)?.revision == stability.revision)
        // Once consumed, an empty or failed recognition must not retry on every sample.
        precondition(!stability.observe(drifted, at: 2))
        precondition(stability.ready(at: 3) == nil)
        let consumedRevision = stability.revision
        stability.reset()
        precondition(stability.revision == consumedRevision + 1)
        precondition(stability.candidateFingerprint == nil)
        precondition(stability.ready(at: 4) == nil)
        precondition(stability.observe(original, at: 4))
        precondition(stability.ready(at: 4.61) != nil)

        // Thumbnail A before/after cannot validate an OCR input captured during transient B.
        let thumbnailBefore = original
        let thumbnailAfter = original
        precondition(!thumbnailBefore.differs(from: thumbnailAfter))
        let rejectedTransientInput = try ExternalOCRFrameFingerprint.matches(input: image(0.4), current: image(1))
        precondition(!rejectedTransientInput)
        let acceptedSamePage = try ExternalOCRFrameFingerprint.matches(input: image(1), current: image(1))
        precondition(acceptedSamePage)
        let acceptedRasterNoise = try ExternalOCRFrameFingerprint.matches(input: image(1), current: image(0.98))
        precondition(acceptedRasterNoise)
        let rejectedSizeChange = try ExternalOCRFrameFingerprint.matches(input: image(1), current: image(1, size: 256))
        precondition(!rejectedSizeChange)

        var runningChanges: [Bool] = []
        let runner = ExternalOCRFollowRunner { runningChanges.append($0) }
        let session = UUID()
        let a = ExternalOCRFollowRunner.Key(session: session, frame: 1)
        let b = ExternalOCRFollowRunner.Key(session: session, frame: 2)
        let c = ExternalOCRFollowRunner.Key(session: session, frame: 3)
        let work = HeldWork()
        runner.offer(a) { await work.run("A", key: a, runner: runner) }
        await waitUntil { work.started == ["A"] }
        runner.offer(b) { await work.run("B", key: b, runner: runner) }
        runner.offer(c) { await work.run("C", key: c, runner: runner) }
        precondition(!runner.isCurrent(a))
        work.finish()
        await waitUntil { work.started == ["A", "C"] }
        precondition(work.published.isEmpty)
        work.finish()
        await waitUntil { !runner.isRunning }
        precondition(work.published == ["C"] && work.maximumActive == 1)
        precondition(runningChanges == [true, false])

        // Returning to identical page pixels gets a fresh revision, never revives old A.
        let revisit = HeldWork()
        let newA = ExternalOCRFollowRunner.Key(session: session, frame: 4)
        runner.offer(a) { await revisit.run("old A", key: a, runner: runner) }
        await waitUntil { revisit.started.count == 1 }
        runner.offer(b) { await revisit.run("B", key: b, runner: runner) }
        runner.offer(newA) { await revisit.run("new A", key: newA, runner: runner) }
        precondition(!runner.isCurrent(a) && runner.isCurrent(newA))
        revisit.finish()
        await waitUntil { revisit.started.count == 2 }
        precondition(revisit.started == ["old A", "new A"] && revisit.published.isEmpty)
        revisit.finish()
        await waitUntil { !runner.isRunning }
        precondition(revisit.published == ["new A"])

        // A brief focus loss resets consumed stability even when the same page returns.
        var pausedStability = ExternalOCRFollowStability()
        pausedStability.observe(original, at: 0)
        let beforePause = pausedStability.ready(at: 0.61)!
        let pausedKey = ExternalOCRFollowRunner.Key(session: session, frame: beforePause.revision)
        let paused = HeldWork()
        runner.offer(pausedKey) { await paused.run("before pause", key: pausedKey, runner: runner) }
        await waitUntil { paused.started.count == 1 }
        runner.invalidate()
        pausedStability.reset()
        precondition(!runner.isCurrent(pausedKey))
        precondition(pausedStability.ready(at: 0.62) == nil)
        precondition(pausedStability.observe(original, at: 0.63))
        precondition(pausedStability.ready(at: 1.0) == nil)
        let afterPause = pausedStability.ready(at: 1.24)!
        precondition(afterPause.revision != beforePause.revision)
        let resumedKey = ExternalOCRFollowRunner.Key(session: session, frame: afterPause.revision)
        runner.offer(resumedKey) { await paused.run("after pause", key: resumedKey, runner: runner) }
        precondition(!runner.isCurrent(pausedKey) && runner.isCurrent(resumedKey))
        precondition(pausedStability.ready(at: 2) == nil)
        paused.finish()
        await waitUntil { paused.started.count == 2 }
        precondition(paused.published.isEmpty)
        paused.finish()
        await waitUntil { !runner.isRunning }
        precondition(paused.published == ["after pause"] && paused.maximumActive == 1)

        let stopped = HeldWork()
        let nextSession = ExternalOCRFollowRunner.Key(session: UUID(), frame: 1)
        runner.offer(a) { await stopped.run("A", key: a, runner: runner) }
        await waitUntil { stopped.started.count == 1 }
        runner.offer(b) { await stopped.run("discarded", key: b, runner: runner) }
        runner.invalidate()
        precondition(!runner.isCurrent(a) && !runner.isCurrent(b) && runner.isRunning)
        runner.offer(nextSession) { await stopped.run("next session", key: nextSession, runner: runner) }
        for _ in 0..<100 { await Task.yield() }
        precondition(stopped.started == ["A"])
        stopped.finish()
        await waitUntil { stopped.started.count == 2 }
        precondition(stopped.published.isEmpty)
        runner.invalidate()
        stopped.finish()
        await waitUntil { !runner.isRunning }
        precondition(stopped.published.isEmpty && stopped.maximumActive == 1)
        print("PASS: fixed-frame stability, latest-only serial drain, pause/reoffer, and actual OCR input validation")
    }
}
