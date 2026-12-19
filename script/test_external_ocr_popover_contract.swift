import Foundation

let root = try String(contentsOfFile: "NativeMac/NativeMacRootView.swift", encoding: .utf8)
let controls = try String(contentsOfFile: "Features/ExternalOCR/ExternalOCRView.swift", encoding: .utf8)
let bridge = String(root[root.range(of: "private struct ExternalOCRControlsPopover")!.lowerBound...])
precondition(bridge.contains("popover.behavior = .applicationDefined"))
precondition(bridge.contains("hidesOnDeactivate = false"))
precondition(bridge.contains("hosting.sizingOptions = [.preferredContentSize]"))
precondition(bridge.contains("if coordinator.popover.contentViewController == nil"))
precondition(bridge.contains("NSWindow.willCloseNotification"))
precondition(bridge.contains("static func dismantleNSView"))
precondition(bridge.contains("isPresented?.wrappedValue = false"))
precondition(!bridge.contains("stop()") && !bridge.contains("endSession"))
precondition(root.contains(".environment(userConfig)") && root.contains(".environment(externalOCRSession)"))
precondition(root.contains(".accessibilityLabel(Text(\"External OCR\"))"))
precondition(controls.contains("Button(\"Close\", systemImage: \"xmark\", action: onClose)"))
precondition(!controls.contains(".onDisappear"))
precondition(!controls.contains("advancedExpanded || errorsExpanded ?"), "Disclosure expansion must not resize the popover")
precondition(controls.contains("Image(decorative: snapshot.image, scale: 1)"), "Preview must not recreate an NSImage on controls updates")
let timing = String(controls[controls.range(of: "private struct ExternalOCRRecognitionTiming")!.lowerBound...])
let mainControls = String(controls[..<controls.range(of: "private struct ExternalOCRRecognitionTiming")!.lowerBound])
precondition(!mainControls.contains("recognitionStartedAt") && !mainControls.contains("recognitionElapsedSeconds"), "Only the timer label observes timing updates")
precondition(timing.contains("TimelineView(.periodic(from: .now, by: 1))"))
precondition(timing.contains("else if let elapsed = session.recognitionElapsedSeconds"), "Completed timing must remain visible")
let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "Localizable.xcstrings"))) as! [String: Any]
let localized = ((catalog["strings"] as! [String: Any])["OCR elapsed: %.1f s"] as! [String: Any])["localizations"] as! [String: Any]
for language in ["en", "zh-Hans"] {
    let unit = (localized[language] as! [String: Any])["stringUnit"] as! [String: Any]
    precondition((unit["value"] as! String).contains("%.1f"))
}
print("PASS: persistent controls, fixed disclosure viewport, direct image preview and isolated localized live/final timing")
