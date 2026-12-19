import Foundation

// Exercise the shipped restart method against controlled busy/selection state, without screen access.
let source = try String(contentsOfFile: "Features/ExternalOCR/ExternalOCRSession.swift", encoding: .utf8)
let begin = source.range(of: "    func recognizeAgain() {")!.lowerBound
let end = source.range(of: "    func recognize() {", range: begin..<source.endIndex)!.lowerBound
let method = String(source[begin..<end])
precondition(source.contains("self?.recognizeAgain()"), "Global shortcut must use the restart path")
let stopStart = source.range(of: "    func stop() {")!.lowerBound
let stopEnd = source.range(of: "    func endSession() {", range: stopStart..<source.endIndex)!.lowerBound
let stop = String(source[stopStart..<stopEnd])
precondition(stop.contains("restartTask?.cancel()") && stop.contains("generation = UUID()"))
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-restart-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let fixture = """
import Foundation
@MainActor final class Session {
    struct Window { let id: Int }
    var permissionGranted = true
    var userConfig: Int? = 1
    var selectedWindowID: Int? = 1
    var windows = [Window(id: 1)]
    var isBusy = false
    var generation = UUID()
    var status = ""
    var restartTask: Task<Void, Never>?
    var captures = 0
    func stop() { restartTask?.cancel(); restartTask = nil; generation = UUID() }
    func recognize() { precondition(!isBusy); stop(); captures += 1 }
\(method)
}
@main struct Tests {
    @MainActor static func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }
    @MainActor static func main() async throws {
        let s = Session()
        s.recognizeAgain()
        precondition(s.captures == 1)
        s.isBusy = true
        s.recognizeAgain()
        s.recognizeAgain()
        try await settle()
        precondition(s.captures == 1, "Must not overlap an active request")
        s.isBusy = false
        try await settle()
        precondition(s.captures == 2, "Repeated presses must coalesce")
        s.isBusy = true
        s.recognizeAgain()
        s.stop()
        s.isBusy = false
        try await settle()
        precondition(s.captures == 2, "Stop must cancel a queued restart")
        s.isBusy = true
        s.recognizeAgain()
        s.generation = UUID()
        s.isBusy = false
        try await settle()
        precondition(s.captures == 2, "Stale session cannot restart")
        s.selectedWindowID = nil
        s.recognizeAgain()
        precondition(s.captures == 2)
        s.selectedWindowID = 1
        s.permissionGranted = false
        s.recognizeAgain()
        precondition(s.captures == 2)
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
print("PASS: immediate restart, request draining, coalescing, stop cancellation and stale-session rejection")
