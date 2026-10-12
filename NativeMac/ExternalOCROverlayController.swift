import AppKit
import OSLog

@MainActor
final class ExternalOCROverlayController {
    private var renderedBlocks: [(block: MangaOCRBlock, panel: NSPanel)] = []
    private var context: RenderContext?
    private var interactionEnabled = true
    private var suspended = false
    private var panels: [NSPanel] { renderedBlocks.map(\.panel) }

    private struct RenderContext: Equatable {
        let imageSize: CGSize
        let screenFrame: CGRect
        let contentLanguage: ContentLanguageProfile
        let scanLength: Int
    }

    enum OverlayError: LocalizedError {
        case tooManyBlocks
        var errorDescription: String? {
            String(localized: "The external OCR overlay contains too many text blocks.")
        }
    }

    func show(
        page: MangaOCRPageResult,
        screenFrame: CGRect,
        contentLanguage: ContentLanguageProfile = .japanese,
        scanLength: Int = 32,
        onDismiss: @escaping () -> Void = {},
        onSelection: @escaping (ExternalOCRSelection, CGRect) -> Void
    ) throws {
        guard page.blocks.count <= 128 else { throw OverlayError.tooManyBlocks }
        close()
        try update(page: page, screenFrame: screenFrame, contentLanguage: contentLanguage,
                   scanLength: scanLength, onDismiss: onDismiss, onSelection: onSelection)
    }

    func update(
        page: MangaOCRPageResult,
        screenFrame: CGRect,
        contentLanguage: ContentLanguageProfile = .japanese,
        scanLength: Int = 32,
        onDismiss: @escaping () -> Void = {},
        onSelection: @escaping (ExternalOCRSelection, CGRect) -> Void
    ) throws {
        guard page.blocks.count <= 128 else { throw OverlayError.tooManyBlocks }
        let nextContext = RenderContext(imageSize: page.imageSize, screenFrame: screenFrame,
                                        contentLanguage: contentLanguage, scanLength: scanLength)
        if context != nextContext {
            for panel in panels { panel.orderOut(nil); panel.close() }
            renderedBlocks.removeAll()
        }
        context = nextContext
        let previous = renderedBlocks
        let retained = ExternalOCRBlockReconciliation.retainedIndices(previous: previous.map(\.block), next: page.blocks)
        var nextBlocks: [(block: MangaOCRBlock, panel: NSPanel)] = []
        for (index, block) in page.blocks.enumerated() {
            if let oldIndex = retained[index] {
                nextBlocks.append(previous[oldIndex])
                continue
            }
            // A single block keeps sentence grouping from joining distinct speech bubbles.
            let regions = MangaOCRRegionBuilder.regions(
                from: MangaOCRPageResult(imageSize: page.imageSize, blocks: [block]),
                pageIndex: 0, idPrefix: "external-\(index)"
            )
            let rects = regions.map {
                ExternalOCRSelectionResolver.screenRect(normalized: $0.normalizedBounds, screenFrame: screenFrame)
            }
            let frame = rects.reduce(CGRect.null) { $0.union($1) }
            guard !frame.isNull, frame.width > 0, frame.height > 0 else { continue }
            let panel = ExternalOCRBlockPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
            let view = ExternalOCRBlockView(frame: CGRect(origin: .zero, size: frame.size))
            view.regions = regions
            view.rects = rects.map { $0.offsetBy(dx: -frame.minX, dy: -frame.minY) }
            view.contentLanguage = contentLanguage
            view.scanLength = scanLength
            view.interactionEnabled = interactionEnabled
            view.setAccessibilityElement(true)
            view.setAccessibilityRole(.textArea)
            view.setAccessibilityValue(block.text)
            view.onSelection = onSelection
            view.onClose = { [weak self] in self?.close(); onDismiss() }
            panel.contentView = view
            if !suspended { panel.orderFrontRegardless() }
            nextBlocks.append((block, panel))
        }
        let retainedIndices = Set(retained.compactMap { $0 })
        for (index, item) in previous.enumerated() where !retainedIndices.contains(index) {
            item.panel.orderOut(nil)
            item.panel.close()
        }
        renderedBlocks = nextBlocks
    }

    func setInteractionEnabled(_ enabled: Bool) {
        interactionEnabled = enabled
        for panel in panels {
            guard let view = panel.contentView as? ExternalOCRBlockView else { continue }
            view.interactionEnabled = enabled
            panel.invalidateCursorRects(for: view)
        }
    }

    func suspend() {
        suspended = true
        setInteractionEnabled(false)
        for panel in panels { panel.orderOut(nil) }
    }

    func resume() {
        suspended = false
        setInteractionEnabled(true)
        for panel in panels { panel.orderFrontRegardless() }
    }

    func close() {
        for panel in panels { panel.orderOut(nil); panel.close() }
        renderedBlocks.removeAll()
        context = nil
        interactionEnabled = true
        suspended = false
    }
}

@MainActor
private final class ExternalOCRBlockPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ExternalOCRBlockView: NSView {
    var regions: [MangaOCRTextRegion] = []
    var rects: [CGRect] = []
    var contentLanguage: ContentLanguageProfile = .japanese
    var scanLength = 32
    var interactionEnabled = true
    var onSelection: ((ExternalOCRSelection, CGRect) -> Void)?
    var onClose: (() -> Void)?
    private var startIndex: Int?
    private var endIndex: Int?
    private var dragged = false

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: interactionEnabled ? .iBeam : .arrow)
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onClose?() } else { super.keyDown(with: event) }
    }
    private func hitIndex(_ event: NSEvent, nearest: Bool = false) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        if let index = rects.firstIndex(where: { $0.contains(point) }) { return index }
        guard nearest else { return nil }
        return rects.indices.min {
            hypot(rects[$0].midX - point.x, rects[$0].midY - point.y)
                < hypot(rects[$1].midX - point.x, rects[$1].midY - point.y)
        }
    }
    override func mouseDown(with event: NSEvent) {
        guard interactionEnabled else { return }
        Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("overlay mouseDown")
        window?.makeKey()
        window?.makeFirstResponder(self)
        startIndex = hitIndex(event)
        endIndex = startIndex
        dragged = false
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard interactionEnabled else { return }
        guard startIndex != nil else { return }
        dragged = true
        endIndex = hitIndex(event, nearest: true)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        guard interactionEnabled else { return }
        Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("overlay mouseUp")
        guard let startIndex, let endIndex, let window else { return }
        let start = regions[startIndex]
        let selection: ExternalOCRSelection?
        if dragged {
            selection = ExternalOCRSelectionResolver.selection(in: start.sentence, from: start.utf16Offset, through: regions[endIndex].utf16Offset)
        } else if let candidate = TextSelectionResolver.lookupCandidate(in: start.sentence, utf16Offset: start.utf16Offset, scanLength: scanLength, contentLanguage: contentLanguage) {
            let sentence = start.sentence as NSString
            let range = sentence.rangeOfComposedCharacterSequences(for: NSRange(location: candidate.utf16Start, length: candidate.text.utf16.count))
            selection = ExternalOCRSelection(text: sentence.substring(with: range), sentence: start.sentence, utf16Offset: range.location)
        } else { selection = nil }
        guard let selection else { return }
        let anchor = rects[startIndex].union(rects[endIndex])
        onSelection?(selection, window.convertToScreen(convert(anchor, to: nil)))
    }
    override func draw(_ dirtyRect: NSRect) {
        // Nonzero alpha makes the window interior mouse-interactive without repainting glyphs.
        NSColor.white.withAlphaComponent(0.02).setFill()
        bounds.fill()
        // Keep the source glyphs visible; OCR hit regions must not repaint or resize them.
        if let startIndex, let endIndex {
            let lower = min(regions[startIndex].utf16Offset, regions[endIndex].utf16Offset)
            let upper = max(regions[startIndex].utf16Offset, regions[endIndex].utf16Offset)
            NSColor.selectedTextBackgroundColor.withAlphaComponent(0.25).setFill()
            for (index, region) in regions.enumerated() where (lower...upper).contains(region.utf16Offset) {
                rects[index].fill()
            }
        }
        NSColor.systemRed.withAlphaComponent(0.7).setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }

}
