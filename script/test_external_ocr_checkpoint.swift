import Foundation

// Exercise the shipped progress gate with a fake monotonic clock and capture/render counters.
let source = try String(contentsOfFile: "Features/ExternalOCR/ExternalOCRSession.swift", encoding: .utf8)
func method(_ start: String, until end: String) -> String {
    let lower = source.range(of: start)!.lowerBound
    let upper = source.range(of: end, range: lower..<source.endIndex)!.lowerBound
    return String(source[lower..<upper])
}
let publish = method("    private func publishProgress", until: "    private func renderProgress")
    .replacingOccurrences(of: "ProcessInfo.processInfo.systemUptime", with: "clock")
let suspend = method("    private func suspendOverlay", until: "    private func startMonitoring")
    .replacingOccurrences(of: "private func", with: "func")
let following = method("    private func startFollowing", until: "    private func pauseFollowing")
precondition(!following.contains("confirmInput("), "resuming the monitor must leave broad changes to the existing new-page runner")
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-checkpoint-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let fixture = """
import Foundation
struct MangaOCRPageResult: Equatable { var blocks: [Int] }
enum ExternalOCRSessionError: Error { case contentChanged }
@MainActor final class Session {
    final class Validation {
        var token = UUID(); var verifiedInput = true; var revision = 0
        var textRegions: [Int] = []; func recordTextRegions(_ page: MangaOCRPageResult) {}
        var baseline = Fingerprint(); var renderedPage: MangaOCRPageResult?
        var lastProgress: (page: MangaOCRPageResult, completed: Int, total: Int, revision: Int, capturedAt: TimeInterval)?
    }
    struct Fingerprint { func localizedChanges(from: Fingerprint, textRegions: [Int]) -> [Int]? { [] } }
    final class Overlay { var closes = 0; func close() { closes += 1 }; func suspend() {} }
    var clock = 0.0; var generation = UUID(); var lookupGeneration = UUID()
    var recognitionPaused = false; var isBusy = true; var overlayVisible = false; var overlaySuspended = false
    var currentValidation: Validation?; var followValidation: Validation?
    var status = ""; var error: String?; var overlay = Overlay()
    var captures = 0; var renders = 0; var checks = 0; var confirmations = 0
    var validKey = true; var validPage = true; var validGeneration = true
    func checkProgressContext(_ state: Validation) throws {
        checks += 1
        guard validGeneration, validKey, state.token == generation else { throw CancellationError() }
    }
    func withActiveRecognition(_ state: Validation, operation: () async throws -> Void) async throws {
        try checkProgressContext(state)
        if recognitionPaused { try await confirmInput(state); recognitionPaused = false }
        try await operation()
    }
    func validatedThumbnail(_ state: Validation) async throws -> Fingerprint {
        captures += 1 // A stable revision needs one capture; revision changes trigger a retry.
        guard validPage else { throw ExternalOCRSessionError.contentChanged }
        return Fingerprint()
    }
    func confirmInput(_ state: Validation) async throws {
        confirmations += 1; captures += 1
        guard validPage else { throw ExternalOCRSessionError.contentChanged }
    }
    func renderProgress(_ page: MangaOCRPageResult, state: Validation) throws {
        renders += 1; state.renderedPage = page; overlaySuspended = false; overlayVisible = !page.blocks.isEmpty
    }
\(publish)
\(suspend)
    func publish(_ page: MangaOCRPageResult, completed: Int = 1, total: Int = 3, state: Validation) async throws {
        try await publishProgress(page, completed: completed, total: total, state: state)
    }
}
@main struct Tests {
    @MainActor static func main() async throws {
        let s = Session(); let state = Session.Validation(); state.token = s.generation
        let page = MangaOCRPageResult(blocks: [1])
        for _ in 0..<100 { try await s.publish(page, state: state) }
        precondition(s.captures == 1 && s.renders == 1 && s.checks >= 200)
        print("100 duplicate checkpoints: capture calls 100 -> 1; renders 100 -> 1 (mock, no timing benchmark)")
        s.clock = 0.2; try await s.publish(page, state: state)
        s.clock = 0.251; try await s.publish(page, state: state)
        precondition(s.captures == 2, "cache hits must not renew its TTL")
        state.revision += 1; try await s.publish(page, state: state)
        precondition(s.captures == 3)
        try await s.publish(page, completed: 2, state: state)
        precondition(s.captures == 4 && s.renders == 1, "failed-region count updates must not re-render unchanged text")
        try await s.publish(page, completed: 2, total: 4, state: state)
        precondition(s.captures == 5)
        let more = MangaOCRPageResult(blocks: [1, 2])
        try await s.publish(more, completed: 2, total: 4, state: state)
        precondition(s.captures == 6 && s.renders == 2)
        try await s.publish(more, completed: 4, total: 4, state: state)
        try await s.publish(more, completed: 4, total: 4, state: state)
        precondition(s.captures == 8, "final publication must always capture afresh")
        let follow = Session.Validation(); follow.lastProgress = state.lastProgress; s.followValidation = follow
        s.suspendOverlay(state)
        precondition(state.lastProgress == nil && follow.lastProgress == nil && s.recognitionPaused)
        try await s.publish(more, completed: 2, total: 4, state: state)
        precondition(s.confirmations == 1 && s.captures == 10 && s.renders == 3 && !s.recognitionPaused)
        // Cached progress cannot bypass source/generation/follow-key validation.
        s.validKey = false
        do { try await s.publish(more, completed: 2, total: 4, state: state); preconditionFailure() }
        catch is CancellationError { }
        s.validKey = true; s.validGeneration = false
        do { try await s.publish(more, completed: 2, total: 4, state: state); preconditionFailure() }
        catch is CancellationError { }
        s.validGeneration = true; s.suspendOverlay(state); s.validPage = false
        do { try await s.publish(more, completed: 2, total: 4, state: state); preconditionFailure() }
        catch ExternalOCRSessionError.contentChanged { }
        precondition(s.recognitionPaused && s.renders == 3, "resume must validate the page before clearing paused or rendering")
        s.validPage = true; let switched = Session.Validation(); switched.token = s.generation
        switched.renderedPage = more
        try await s.publish(more, completed: 2, total: 4, state: switched)
        precondition(s.currentValidation === switched && s.renders == 4)
        let unknown = Session(); let detection = Session.Validation(); detection.token = unknown.generation
        for _ in 0..<100 { try await unknown.publish(.init(blocks: []), completed: 0, total: 0, state: detection) }
        precondition(unknown.captures == 1 && unknown.renders == 0, "unknown detection-stage checkpoints should share the short TTL")
    }
}
"""
let input = directory.appendingPathComponent("main.swift")
let executable = directory.appendingPathComponent("test")
try fixture.write(to: input, atomically: true, encoding: .utf8)
func run(_ command: String, _ args: [String]) throws {
    let process = Process(); process.executableURL = URL(fileURLWithPath: command); process.arguments = args
    try process.run(); process.waitUntilExit(); precondition(process.terminationStatus == 0)
}
try run("/usr/bin/xcrun", ["swiftc", "-parse-as-library", input.path, "-o", executable.path])
try run(executable.path, [])
print("PASS: bounded duplicate checkpoint reuse; fresh changes/finals/resume; unchanged text avoids rebuilding overlays")
