import CoreGraphics
import Foundation

nonisolated struct ExternalOCRSelection: Equatable, Sendable {
    let text: String
    let sentence: String
    let utf16Offset: Int
}

nonisolated enum ExternalOCRSelectionResolver {
    /// Character boundaries preserve emoji and combining sequences and disambiguate repeated words.
    static func selection(in sentence: String, from start: Int, through end: Int) -> ExternalOCRSelection? {
        let offsets = sentence.indices.map { sentence[..<$0].utf16.count }
        guard offsets.contains(start), offsets.contains(end) else { return nil }
        let lower = min(start, end)
        let last = max(start, end)
        let upper = offsets.first(where: { $0 > last }) ?? sentence.utf16.count
        let text = (sentence as NSString).substring(with: NSRange(location: lower, length: upper - lower))
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ExternalOCRSelection(text: text, sentence: sentence, utf16Offset: lower)
    }

    static func screenRect(normalized: CGRect, screenFrame: CGRect) -> CGRect {
        CGRect(x: screenFrame.minX + normalized.minX * screenFrame.width,
               y: screenFrame.minY + normalized.minY * screenFrame.height,
               width: normalized.width * screenFrame.width,
               height: normalized.height * screenFrame.height)
    }
}
