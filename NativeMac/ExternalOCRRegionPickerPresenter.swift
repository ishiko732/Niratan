import AppKit
import SwiftUI

@MainActor
final class ExternalOCRRegionPickerPresenter: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var cancel: (() -> Void)?

    func present(image: CGImage, onSelect: @escaping (CGRect?) -> Void, onCancel: @escaping () -> Void) {
        close()
        let available = NSScreen.main?.visibleFrame.size ?? NSSize(width: 852, height: 714)
        let size = NSSize(width: max(620, min(820, available.width - 32)),
                          height: max(500, min(650, available.height - 64)))
        let pickerWindow = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                    styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        pickerWindow.title = String(localized: "Choose OCR Region")
        pickerWindow.appearance = NSApp.keyWindow?.effectiveAppearance
        pickerWindow.minSize = NSSize(width: 620, height: 500)
        pickerWindow.isReleasedWhenClosed = false
        pickerWindow.delegate = self
        pickerWindow.contentView = NSHostingView(rootView: ExternalOCRRegionPicker(
            image: image,
            onSelect: { [weak self, weak pickerWindow] rect in
                guard let self, let pickerWindow, self.window === pickerWindow else { return }
                self.close()
                onSelect(rect)
            },
            onCancel: { [weak self, weak pickerWindow] in
                guard let self, let pickerWindow, self.window === pickerWindow else { return }
                self.close()
                onCancel()
            }
        ))
        window = pickerWindow
        cancel = onCancel
        pickerWindow.center()
        NSApp.activate(ignoringOtherApps: true)
        pickerWindow.makeKeyAndOrderFront(nil)
    }

    func close() {
        let previous = window
        window = nil
        cancel = nil
        previous?.delegate = nil
        previous?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        let onCancel = cancel
        window = nil
        cancel = nil
        closing.delegate = nil
        onCancel?()
    }
}
