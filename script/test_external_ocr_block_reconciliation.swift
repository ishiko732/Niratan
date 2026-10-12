// test-sources: Features/Manga/OCR/MangaOCRTypes.swift NativeMac/ExternalOCRBlockReconciliation.swift
import Foundation

@main
struct ExternalOCRBlockReconciliationTests {
    static func main() {
        func matches(_ previous: [String], _ next: [String]) -> [Int?] {
            ExternalOCRBlockReconciliation.retainedIndices(previous: previous, next: next)
        }
        assert(matches([], ["new"]) == [nil])
        assert(matches(["selected", "other"], ["other", "selected", "new"]) == [1, 0, nil])
        // Containment suppression removes the old block rather than appending forever.
        assert(matches(["contained", "selected"], ["selected", "container"]) == [1, nil])
        assert(matches(["old text"], ["corrected text"]) == [nil])
        assert(matches(["same", "same"], ["same", "same", "same"]) == [0, 1, nil])
        assert(matches(["removed"], []).isEmpty)
        let original = MangaOCRBlock(box: CGRect(x: 10, y: 20, width: 30, height: 40), isVertical: true, text: "猫")
        var corrected = original
        corrected.text = "犬"
        var moved = original
        moved.box.origin.x += 1
        var horizontal = original
        horizontal.isVertical = false
        assert(ExternalOCRBlockReconciliation.retainedIndices(previous: [original], next: [original]) == [0])
        assert(ExternalOCRBlockReconciliation.retainedIndices(previous: [original], next: [corrected, moved, horizontal]) == [nil, nil, nil])
        print("External OCR block reconciliation tests passed")
    }
}
