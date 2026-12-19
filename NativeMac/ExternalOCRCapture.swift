import AppKit
import ScreenCaptureKit

nonisolated struct ExternalOCRWindow: Identifiable, Sendable {
    let id: CGWindowID
    let title: String
    let ownerName: String
    let ownerPID: pid_t
    // Quartz global points, with the primary display's upper-left as origin.
    let frame: CGRect
    var hasExplicitTitle = true
}

nonisolated struct ExternalOCRSnapshot: Identifiable, Sendable {
    let id: UUID
    let image: CGImage
    let window: ExternalOCRWindow
    let screenFrame: CGRect
}

nonisolated enum ExternalOCRCaptureError: LocalizedError {
    case permissionRequired
    case windowUnavailable
    case invalidDimensions

    var errorDescription: String? {
        switch self {
        case .permissionRequired: String(localized: "external_ocr_permission_required")
        case .windowUnavailable: String(localized: "external_ocr_window_unavailable")
        case .invalidDimensions: String(localized: "external_ocr_invalid_dimensions")
        }
    }
}

nonisolated enum ExternalOCRGeometry {
    static func appKitFrame(quartzFrame: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        CGRect(x: quartzFrame.minX, y: primaryDisplayHeight - quartzFrame.maxY,
               width: quartzFrame.width, height: quartzFrame.height)
    }

    static func pixelSize(points: CGSize, scale: CGFloat, maximumDimension: Int? = nil) throws -> CGSize {
        guard points.width.isFinite, points.height.isFinite, scale.isFinite,
              points.width > 0, points.height > 0, scale > 0 else {
            throw ExternalOCRCaptureError.invalidDimensions
        }
        var width = points.width * scale
        var height = points.height * scale
        guard width.isFinite, height.isFinite else { throw ExternalOCRCaptureError.invalidDimensions }
        if let maximumDimension {
            guard (1...8192).contains(maximumDimension) else { throw ExternalOCRCaptureError.invalidDimensions }
            let ratio = min(1, CGFloat(maximumDimension) / max(width, height))
            width *= ratio
            height *= ratio
        }
        width = max(1, width.rounded(.up))
        height = max(1, height.rounded(.up))
        guard width <= 8192, height <= 8192, width * height <= 40_000_000 else {
            throw ExternalOCRCaptureError.invalidDimensions
        }
        return CGSize(width: width, height: height)
    }
}

@MainActor
final class ExternalOCRCapture {
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    // Only call from an explicit user action; listing and capturing never prompt.
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    func windows() async throws -> [ExternalOCRWindow] {
        guard Self.hasPermission else { throw ExternalOCRCaptureError.permissionRequired }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        return content.windows.compactMap(Self.externalWindow).sorted {
            $0.ownerName.localizedStandardCompare($1.ownerName) == .orderedAscending
                || ($0.ownerName == $1.ownerName && $0.title.localizedStandardCompare($1.title) == .orderedAscending)
        }
    }

    func capture(windowID: CGWindowID, expectedOwnerPID: pid_t? = nil, maximumDimension: Int? = nil) async throws -> ExternalOCRSnapshot {
        guard Self.hasPermission else { throw ExternalOCRCaptureError.permissionRequired }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let source = content.windows.first(where: { $0.windowID == windowID }),
              let window = Self.externalWindow(source),
              expectedOwnerPID == nil || window.ownerPID == expectedOwnerPID else { throw ExternalOCRCaptureError.windowUnavailable }
        let filter = SCContentFilter(desktopIndependentWindow: source)
        let size = try ExternalOCRGeometry.pixelSize(points: window.frame.size,
                                                    scale: CGFloat(filter.pointPixelScale),
                                                    maximumDimension: maximumDimension)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.showsCursor = false
        configuration.showMouseClicks = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.includeChildWindows = false
        configuration.captureResolution = .best
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()
        // Reject a closed/moved/resized window instead of placing old pixels at new coordinates.
        guard let current = Self.currentWindowFrame(id: windowID, expectedOwnerPID: window.ownerPID), current == window.frame else {
            throw ExternalOCRCaptureError.windowUnavailable
        }
        return ExternalOCRSnapshot(id: UUID(), image: image, window: window,
                                   screenFrame: ExternalOCRGeometry.appKitFrame(
                                    quartzFrame: window.frame,
                                    primaryDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height))
    }

    static func currentWindowFrame(id: CGWindowID, expectedOwnerPID: pid_t? = nil, onScreenOnly: Bool = true) -> CGRect? {
        let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionIncludingWindow]
        guard let entries = CGWindowListCopyWindowInfo(options, onScreenOnly ? kCGNullWindowID : id) as? [[String: Any]],
              let entry = entries.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }),
              (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              expectedOwnerPID == nil || (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == expectedOwnerPID,
              let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds), frame.width > 0, frame.height > 0 else { return nil }
        return frame
    }

    static func isFrontmostWindow(id: CGWindowID, ownerPID: pid_t) -> Bool {
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        let first = entries.first { entry in
            guard (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ProcessInfo.processInfo.processIdentifier,
                  NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular,
                  (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.width > 0, frame.height > 0 else { return false }
            return true
        }
        return (first?[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id
            && (first?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ownerPID
    }

    private static func externalWindow(_ source: SCWindow) -> ExternalOCRWindow? {
        guard source.isOnScreen, source.windowLayer == 0,
              let application = source.owningApplication,
              application.processID != ProcessInfo.processInfo.processIdentifier,
              application.processID > 0,
              NSRunningApplication(processIdentifier: application.processID)?.activationPolicy == .regular,
              source.frame.width > 0, source.frame.height > 0,
              !source.frame.isInfinite, !source.frame.isNull else { return nil }
        let title = source.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ExternalOCRWindow(id: source.windowID, title: title.isEmpty ? application.applicationName : title,
                                 ownerName: application.applicationName, ownerPID: application.processID,
                                 frame: source.frame, hasExplicitTitle: !title.isEmpty)
    }
}
