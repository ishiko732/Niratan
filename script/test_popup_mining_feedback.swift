import Foundation

// Render the shipped native banner with synthetic results; never contact Anki.
let popup = try String(contentsOfFile: "Features/Popup/PopupView.swift", encoding: .utf8)
let types = popup[popup.range(of: "struct AnkiMiningToast:")!.lowerBound..<popup.range(of: "private struct ContextMiningDraft:")!.lowerBound]
let mining = try String(contentsOfFile: "Features/Popup/AnkiMining.swift", encoding: .utf8)
let results = mining[mining.range(of: "enum AnkiMiningStatus:")!.lowerBound..<mining.range(of: "private var activeProfileChangedMiningResult:")!.lowerBound]
let content = popup[popup.range(of: "private func popupContent(")!.lowerBound..<popup.range(of: "    var body: some View {", range: popup.range(of: "private func popupContent(")!.upperBound..<popup.endIndex)!.lowerBound]
precondition(!content.contains("AnkiMiningToastView") && !content.contains("miningToast"),
             "Mining feedback must never change the WebView's position or viewport")
precondition(popup.contains("if placement != .panelSurface, let miningToast"), "Panel feedback must not use the WebView overlay")
precondition(popup.components(separatedBy: "showMiningToast(for: result)").count == 4,
             "Direct, WebView/preflight, and context-confirm feedback must share the visible path")
let panel = try String(contentsOfFile: "NativeMac/QuickLookupPanelController.swift", encoding: .utf8)
precondition(panel.contains("placement: .panelSurface"), "Root and nested panels use the same feedback placement")
precondition(panel.contains("self.coordinator === coordinator"), "Old sessions must not report into a replacement popup")
precondition(panel.contains("if feedbackPanel?.frame.contains(point) == true { return }"),
             "Feedback interactions must not dismiss a lookup or nested popup")
let feedbackTypes = panel[panel.range(of: "private final class QuickLookupFeedbackPanel:")!.lowerBound..<panel.range(of: "private struct QuickLookupStatusView:")!.lowerBound]
let feedbackMethods = panel[panel.range(of: "    private func presentMiningFeedback(")!.lowerBound..<panel.range(of: "    private func presentStatus(")!.lowerBound]
let work = FileManager.default.temporaryDirectory.appendingPathComponent("mining-feedback-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: work) }
let fixture = """
import AppKit
import SwiftUI
import WebKit
\(results)
\(types)
enum QuickLookupPanelGeometry {}
\(feedbackTypes)
@MainActor private final class FeedbackHarness {
    struct Entry { let panel: NSPanel }
    var panelEntries: [UUID: Entry] = [:]
    var popupOrder: [UUID] = []
    var feedbackPanel: QuickLookupFeedbackPanel?
    var feedbackOwnerID: UUID?
    var feedbackDismissTask: Task<Void, Never>?
    \(feedbackMethods)

    func verify(_ cases: [AnkiMiningResult]) {
        let id = UUID()
        let owner = NSPanel(contentRect: CGRect(x: 120, y: 200, width: 420, height: 320),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 420, height: 320), configuration: configuration)
        owner.contentView = web
        panelEntries[id] = Entry(panel: owner)
        popupOrder = [id]
        let ownerFrame = owner.frame
        let webFrame = web.frame
        let responder = owner.firstResponder
        var previous: NSPanel?
        for result in cases {
            presentMiningFeedback(result, ownerID: id)
            let feedback = feedbackPanel!
            precondition(!feedback.canBecomeKey && !feedback.canBecomeMain)
            precondition(feedback.parent === owner && feedback.isVisible)
            precondition(owner.frame == ownerFrame && web.frame == webFrame,
                         "Feedback must never move or resize the dictionary")
            precondition(owner.firstResponder === responder, "Feedback must preserve the text selection responder")
            if let previous { precondition(previous.parent == nil && !previous.isVisible) }
            previous = feedback
        }
        closeMiningFeedback()
        precondition(feedbackPanel == nil && feedbackOwnerID == nil && feedbackDismissTask == nil)
        precondition(previous?.parent == nil && previous?.isVisible == false)
    }
}
@main struct Tests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let cases: [AnkiMiningResult] = [
            .added(noteID: 1, "Synthetic success"), .duplicate("Synthetic duplicate"),
            .pending("Synthetic pending"),
            .failed(String(repeating: "Synthetic long error message with details. ", count: 25))
        ]
        let harness = FeedbackHarness()
        let headless = ProcessInfo.processInfo.environment["HOSHI_FEEDBACK_HEADLESS"] == "1"
        if !headless { harness.verify(cases) }
        let screen = CGRect(x: -1200, y: 0, width: 1200, height: 900)
        for origin in [CGPoint(x: -1000, y: 400), CGPoint(x: -800, y: 650), CGPoint(x: -800, y: 0)] {
            let parent = CGRect(origin: origin, size: CGSize(width: 420, height: 240))
            let frame = QuickLookupPanelGeometry.feedbackFrame(parent: parent,
                size: CGSize(width: 420, height: 160), visibleFrame: screen)
            precondition(screen.contains(frame) && !frame.intersects(parent),
                         "Feedback must fit the screen without covering the dictionary")
        }
        for result in cases {
            let renderer = ImageRenderer(content:
                AnkiMiningToastView(toast: AnkiMiningToast(result: result), messageHeightLimit: 64)
                    .frame(width: result.status == .failed ? 300 : 220).background(Color.white)
            )
            renderer.scale = 2
            let image = renderer.cgImage!
            precondition(image.width == (result.status == .failed ? 600 : 440))
            precondition(image.height >= 64 && image.height <= (result.status == .failed ? 240 : 120),
                         "Banner must stay bounded and leave room for the dictionary")
            let host = NSHostingView(rootView:
                AnkiMiningToastView(toast: AnkiMiningToast(result: result), messageHeightLimit: 64)
                    .frame(width: result.status == .failed ? 300 : 220)
                    .glassEffect(.regular, in: .rect(cornerRadius: 12)))
            precondition(host.fittingSize.height <= (result.status == .failed ? 120 : 60),
                         "Native fitting size must not reserve a tall message area for a short status")
            let bitmap = NSBitmapImageRep(cgImage: image)
            var textPixels = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in (bitmap.pixelsWide / 5)..<bitmap.pixelsWide {
                    let color = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
                    if max(color.redComponent, color.greenComponent, color.blueComponent) < 0.4 {
                        textPixels += 1
                    }
                }
            }
            precondition(textPixels > 100, "Status title must remain visible even for long errors")
            if let output = ProcessInfo.processInfo.environment["HOSHI_FEEDBACK_FIXTURE_DIR"] {
                try bitmap.representation(using: .png, properties: [:])!.write(
                    to: URL(fileURLWithPath: output).appendingPathComponent(result.status.rawValue + ".png")
                )
            }
        }
    }
}
"""
let input = work.appendingPathComponent("main.swift")
let executable = work.appendingPathComponent("test")
try fixture.write(to: input, atomically: true, encoding: .utf8)
func run(_ arguments: [String]) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: arguments[0])
    task.arguments = Array(arguments.dropFirst())
    try task.run()
    task.waitUntilExit()
    precondition(task.terminationStatus == 0)
}
try run(["/usr/bin/xcrun", "swiftc", "-parse-as-library", input.path, "-o", executable.path])
try run([executable.path])
print(ProcessInfo.processInfo.environment["HOSHI_FEEDBACK_HEADLESS"] == "1"
    ? "PASS: headless compact rendering, native fitting sizes and geometry; live panel checks skipped"
    : "PASS: compact feedback panels, all statuses, stable dictionary frame, responder and replacement")
