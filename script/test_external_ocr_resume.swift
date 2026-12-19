import Foundation

// Run the shipped pause gate and follow lifecycle with controlled source state, without screen/server access.
let source = try String(contentsOfFile: "Features/ExternalOCR/ExternalOCRSession.swift", encoding: .utf8)
func method(_ start: String, until end: String) -> String {
    let lower = source.range(of: start)!.lowerBound
    let upper = source.range(of: end, range: lower..<source.endIndex)!.lowerBound
    return String(source[lower..<upper])
}
let gate = method("    private func withActiveRecognition", until: "    private func recognizePage")
    .replacingOccurrences(of: ".milliseconds(500)", with: ".milliseconds(1)")
let progressCheck = method("    private func checkProgressContext", until: "    // Keep the provider")
let pause = method("    private func pauseFollowing", until: "    private func reconsiderFollowFrame")
    .replacingOccurrences(of: "private func", with: "func")
let publish = method("    private func publishProgress", until: "    private func renderProgress")
let recognition = method("    private func recognizeStablePage", until: "    private func restoreVariant")
precondition(publish.contains("try await withActiveRecognition(state)"))
precondition(recognition.contains("try await withActiveRecognition(state)"))
precondition(source.contains("if self.followValidation != nil, fingerprint.localizedChanges(from: reference.baseline, textRegions: reference.textRegions) != nil"))
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-resume-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let fixture = """
import Foundation
enum ExternalOCRSessionError: Error { case notFrontmost, contentChanged, profileChanged }
@MainActor final class Session {
    final class Validation { var token = UUID(); var followKey: Int?; var reference: Int?; var recognitionOffered = true }
    final class Runner { var current: Int? = 1; func isCurrent(_ key: Int) -> Bool { current == key }; func invalidate() { current = nil } }
    struct Stability { var resets = 0; mutating func reset() { resets += 1 } }
    var generation = UUID()
    var recognitionStartedAt: Date? = Date()
    var recognitionPaused = false
    var frontmost = true
    var samePage = true
    var sameProfile = true
    var followRunner = Runner()
    var followStability = Stability()
    var followValidation: Validation?
    var currentValidation: Validation?
    var followActive = true
    var pauses = 0
    var confirmations = 0
    var interruptConfirmation = false
    var sent: [Int] = []
    var completed: [Int] = []
    var published: [Int] = []
    var held: CheckedContinuation<Void, Never>?
    func checkContext(_ state: Validation) throws {
        try Task.checkCancellation()
        guard generation == state.token else { throw CancellationError() }
        guard sameProfile else { throw ExternalOCRSessionError.profileChanged }
        guard frontmost else { throw ExternalOCRSessionError.notFrontmost }
    }
    func confirmInput(_ state: Validation) async throws {
        try checkProgressContext(state)
        confirmations += 1
        if interruptConfirmation { interruptConfirmation = false; frontmost = false; throw ExternalOCRSessionError.notFrontmost }
        guard samePage else { throw ExternalOCRSessionError.contentChanged }
    }
    func suspendOverlay(_ state: Validation) { pauses += 1 }
\(progressCheck)
\(gate)
\(pause)
    func run(_ state: Validation) async throws {
        for index in 1...3 {
            try await withActiveRecognition(state) { try await confirmInput(state) }
            sent.append(index)
            await withCheckedContinuation { held = $0 }
            completed.append(index)
            try await withActiveRecognition(state) {
                try await confirmInput(state)
                published.append(index)
            }
        }
        try await withActiveRecognition(state) { try await confirmInput(state); state.reference = 1 }
    }
    func finish() { let continuation = held!; held = nil; continuation.resume() }
}
@main struct Tests {
    @MainActor static func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<2000 { if predicate() { return }; try await Task.sleep(for: .milliseconds(1)) }
        preconditionFailure("resume gate timed out")
    }
    @MainActor static func main() async throws {
        // Already-sent region completes while away, but the next request waits. Repeated app switches retain progress.
        let s = Session(); let state = Session.Validation(); state.token = s.generation; state.followKey = 1; s.followValidation = state
        let work = Task { try await s.run(state) }
        try await wait { s.sent == [1] }
        s.frontmost = false; s.pauseFollowing(state); s.finish()
        try await wait { s.pauses > 1 }
        precondition(s.recognitionPaused)
        let startedBeforeWait = s.recognitionStartedAt!
        try await Task.sleep(for: .milliseconds(15))
        precondition(s.recognitionStartedAt!.timeIntervalSince(startedBeforeWait) >= 0.010, "paused time must not inflate recognition elapsed time")
        precondition(s.completed == [1] && s.sent == [1] && s.published.isEmpty)
        precondition(s.followRunner.current == 1 && s.followStability.resets == 0 && state.recognitionOffered)
        s.frontmost = true
        try await wait { s.sent == [1, 2] }
        s.frontmost = false; s.pauseFollowing(state); let priorPauses = s.pauses; s.finish()
        try await wait { s.pauses > priorPauses }
        precondition(s.published == [1] && s.sent == [1, 2])
        s.frontmost = true
        try await wait { s.sent == [1, 2, 3] }
        // Losing foreground during the last confirmation retries it instead of losing the final result.
        s.interruptConfirmation = true; let finalPauses = s.pauses; s.finish()
        try await wait { s.pauses > finalPauses }
        precondition(s.published == [1, 2] && state.reference == nil)
        s.frontmost = true; try await work.value
        precondition(!s.recognitionPaused)
        precondition(s.sent == [1, 2, 3] && s.completed == [1, 2, 3] && s.published == [1, 2, 3] && state.reference == 1)
        s.followValidation = nil; s.pauseFollowing(state)
        precondition(s.followRunner.current == nil && s.followStability.resets == 1)
        // A new page is rejected before any remaining old-page request or result is published.
        let changed = Session(); let changedState = Session.Validation(); changedState.token = changed.generation
        let changedWork = Task { try await changed.run(changedState) }
        try await wait { changed.sent == [1] }
        changed.frontmost = false; changed.finish(); try await wait { changed.pauses > 0 }
        changed.samePage = false; changed.frontmost = true
        do { try await changedWork.value; preconditionFailure("new page must discard old work") }
        catch ExternalOCRSessionError.contentChanged { }
        precondition(changed.sent == [1] && changed.published.isEmpty)
        // Stop/config generation, Profile and follow-key invalidation release an offscreen wait immediately.
        for reason in 0..<3 {
            let invalid = Session(); let invalidState = Session.Validation(); invalidState.token = invalid.generation; invalidState.followKey = 1
            invalid.frontmost = false
            let waiting = Task { try await invalid.run(invalidState) }
            try await wait { invalid.pauses > 0 }
            switch reason { case 0: invalid.generation = UUID(); case 1: invalid.sameProfile = false; default: invalid.followRunner.invalidate() }
            do { try await waiting.value; preconditionFailure("invalidated wait must exit") }
            catch is CancellationError { precondition(reason != 1) }
            catch ExternalOCRSessionError.profileChanged { precondition(reason == 1) }
            precondition(invalid.sent.isEmpty && invalid.published.isEmpty)
        }
    }
}
"""
let input = directory.appendingPathComponent("main.swift")
let executable = directory.appendingPathComponent("test")
try fixture.write(to: input, atomically: true, encoding: .utf8)
func run(_ command: String, _ args: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: command)
    process.arguments = args
    try process.run()
    process.waitUntilExit()
    precondition(process.terminationStatus == 0)
}
try run("/usr/bin/xcrun", ["swiftc", "-parse-as-library", input.path, "-o", executable.path])
try run(executable.path, [])
print("PASS: completed boxes survive repeated app switches; no offscreen sends; final confirmation retries; new page/stop/Profile/key discard old work")
