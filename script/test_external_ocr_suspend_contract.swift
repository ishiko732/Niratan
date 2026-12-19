import Foundation

func source(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }
func section(_ text: String, _ start: String, _ end: String) -> String {
    guard let lower = text.range(of: start)?.upperBound,
          let upper = text.range(of: end, range: lower..<text.endIndex)?.lowerBound else {
        fatalError("Missing lifecycle section: \(start)")
    }
    return String(text[lower..<upper])
}
let overlay = try source("NativeMac/ExternalOCROverlayController.swift")
let session = try source("Features/ExternalOCR/ExternalOCRSession.swift")
let hidden = section(overlay, "func suspend() {", "func resume() {")
let resumed = section(overlay, "func resume() {", "func close() {")
precondition(hidden.contains("orderOut(nil)") && !hidden.contains("panels.removeAll") && !hidden.contains("panel.close()"))
precondition(resumed.contains("orderFrontRegardless()") && !resumed.contains("show(") && !resumed.contains("recognize("))
let suspendSession = section(session, "private func suspendOverlay", "private func startMonitoring")
precondition(suspendSession.contains("overlay.suspend()") && !suspendSession.contains("stop()") && suspendSession.range(of: #"\bgeneration\s*=(?!=)"#, options: .regularExpression) == nil)
let monitoring = section(session, "private func startMonitoring", "private func lookup")
precondition(monitoring.contains("let active = self.currentValidation ?? state"))
precondition(monitoring.contains("try await self.validate(active)"))
precondition(monitoring.contains("self.overlaySuspended && !self.isBusy"))
let offscreen = section(monitoring, "catch ExternalOCRSessionError.notFrontmost", "catch is CancellationError")
precondition(offscreen.contains("suspendOverlay(state)") && offscreen.contains("continue") && !offscreen.contains("stop()"))
print("PASS: temporary hide retains panels/session; restore validates and never constructs or recognizes text")
