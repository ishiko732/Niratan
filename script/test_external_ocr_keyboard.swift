import Foundation

let source = try String(contentsOfFile: "NativeMac/ExternalOCROverlayController.swift", encoding: .utf8)
let routing = String(source[source.range(of: "struct ExternalOCRInputRouting {")!.lowerBound...])
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-keyboard-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let fixture = """
import AppKit
\(routing)
func event(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ type: NSEvent.EventType = .keyDown, repeatKey: Bool = false) -> NSEvent {
    NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
        windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
        isARepeat: repeatKey, keyCode: code)!
}
precondition(ExternalOCRInputRouting.isCopy(event("c", 8, .command), hasSelection: true))
precondition(!ExternalOCRInputRouting.isCopy(event("c", 8, .command), hasSelection: false))
for flags: NSEvent.ModifierFlags in [[], .control, [.command, .shift], [.command, .option], [.command, .control]] {
    precondition(!ExternalOCRInputRouting.isCopy(event("c", 8, flags), hasSelection: true))
}
for (key, code): (String, UInt16) in [("v", 9), (" ", 49), ("", 53), ("", 123), ("", 124), ("", 125), ("", 126), ("", 116), ("", 121)] {
    precondition(!ExternalOCRInputRouting.isCopy(event(key, code, .command), hasSelection: true))
    precondition(!ExternalOCRInputRouting.isCopy(event(key, code), hasSelection: true))
}
precondition(!ExternalOCRInputRouting.isCopy(event("c", 8, .command, .keyUp), hasSelection: true))
var state = ExternalOCRInputRouting()
precondition(state.forward(event("c", 8, .command), hasSelection: true) == false)
precondition(state.forward(event("c", 8, .command, repeatKey: true), hasSelection: false) == false)
precondition(state.forward(event("c", 8, .command, .keyUp), hasSelection: false) == false)
precondition(state.forward(event("c", 8, .command, .keyUp), hasSelection: true) == true)
precondition(state.forward(event("c", 8, .command), hasSelection: false) == true)
precondition(state.forward(event("c", 8, .command, repeatKey: true), hasSelection: true) == true)
let scroll = NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
    wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0)!)!
precondition(state.forward(scroll, hasSelection: true))
precondition(state.forward(event("c", 8, .command, .keyUp), hasSelection: true) == true)
precondition(state.forward(event("", 123), hasSelection: true) == true)
state = ExternalOCRInputRouting()
precondition(state.forward(event("", 123, [], .keyUp), hasSelection: true) == true)
precondition(state.forward(event("c", 8, .command, repeatKey: true), hasSelection: true) == true)
"""
let input = directory.appendingPathComponent("main.swift")
let executable = directory.appendingPathComponent("test")
try fixture.write(to: input, atomically: true, encoding: .utf8)
func run(_ command: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: command)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    precondition(process.terminationStatus == 0)
}
try run("/usr/bin/xcrun", ["swiftc", input.path, "-o", executable.path])
try run(executable.path, [])
precondition(source.contains("event.window ?? NSApp.keyWindow"))
precondition(source.contains("panels.contains(where: { $0 === panel })"))
precondition(source.contains("original.postToPid(target.ownerPID)"))
precondition(!source.contains(".post(tap:"))
precondition(source.contains("CGPreflightPostEventAccess()"))
precondition(!source.contains("CGRequestPostEventAccess"))
precondition(source.contains("clearSelections(except: event.window as? ExternalOCRBlockPanel)"))
precondition(source.contains("for panel in panels where panel !== selectedPanel"))
precondition(source.contains("MainActor.assumeIsolated { self?.clearSelections(except: nil) }"))
precondition(source.contains("expectedOwnerPID: target.ownerPID) == target.frame"))
precondition(source.contains("forwardedKeys.removeValue(forKey: event.keyCode)"))
let popup = try String(contentsOfFile: "NativeMac/QuickLookupPanelController.swift", encoding: .utf8)
precondition(popup.contains("guard !((event.window ?? NSApp.keyWindow) is ExternalOCRBlockPanel) else { return event }"))
print("PASS: read-only OCR copy routing; navigation/paste/control shortcuts pass to exact source; no events posted")
