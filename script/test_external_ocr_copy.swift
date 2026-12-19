import Foundation

// Run the actual responder methods with a private pasteboard and controlled visibility.
let source = try String(contentsOfFile: "NativeMac/ExternalOCROverlayController.swift", encoding: .utf8)
let start = source.range(of: "    var canCopy: Bool {")!.lowerBound
let end = source.range(of: "    private func hitIndex", range: start..<source.endIndex)!.lowerBound
let methods = String(source[start..<end])
    .replacingOccurrences(of: "window?.isVisible == true", with: "visible")
    .replacingOccurrences(of: "NSPasteboard.general", with: "pasteboard")
let routing = String(source[source.range(of: "struct ExternalOCRInputRouting {")!.lowerBound...])
precondition(source.contains("selectedText = markedSelection?.text"))
precondition(!source.contains("selectedText = selection.text"), "Copy must not use the longer lookup candidate")
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-copy-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let fixture = """
import AppKit
\(routing)
@MainActor final class SelectionView: NSView, NSUserInterfaceValidations {
    var visible = true
    var interactionEnabled = true
    var selectedText: String?
    var startIndex: Int?
    var endIndex: Int?
    var dragged = false
    var onClose: (() -> Void)?
    let pasteboard = NSPasteboard(name: .init("NiratanCopyTest-" + UUID().uuidString))
\(methods)
}
@main struct Tests {
    @MainActor static func main() {
        let view = SelectionView()
        let menu = NSMenuItem(title: "Copy", action: #selector(SelectionView.copy(_:)), keyEquivalent: "c")
        view.pasteboard.clearContents()
        view.pasteboard.setString("sentinel", forType: .string)
        view.copy(nil)
        precondition(view.pasteboard.string(forType: .string) == "sentinel")
        precondition(!view.validateUserInterfaceItem(menu))
        view.selectedText = "インベント"
        precondition(view.validateUserInterfaceItem(menu))
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "c", charactersIgnoringModifiers: "c",
            isARepeat: false, keyCode: 8)!
        precondition(view.performKeyEquivalent(with: event))
        precondition(view.pasteboard.string(forType: .string) == "インベント")
        view.startIndex = 1
        view.endIndex = 2
        view.dragged = true
        view.clearSelection()
        precondition(view.selectedText == nil && view.startIndex == nil && view.endIndex == nil && !view.dragged)
        precondition(!view.validateUserInterfaceItem(menu))
        view.selectedText = "👨‍👩‍👧‍👦e\\u{301}"
        view.copy(nil)
        precondition(view.pasteboard.string(forType: .string) == view.selectedText)
        let copied = view.pasteboard.string(forType: .string)
        view.selectedText = "stale"
        view.visible = false
        view.copy(nil)
        precondition(view.pasteboard.string(forType: .string) == copied)
        view.visible = true
        view.interactionEnabled = false
        view.copy(nil)
        precondition(view.pasteboard.string(forType: .string) == copied)
        precondition(!view.validateUserInterfaceItem(menu))
        view.pasteboard.releaseGlobally()
    }
}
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
try run("/usr/bin/xcrun", ["swiftc", "-parse-as-library", input.path, "-o", executable.path])
try run(executable.path, [])
print("PASS: command-C/menu copy, exact Unicode selection, and inactive selection protection; private pasteboard only")
