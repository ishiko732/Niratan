import Foundation

extension ExternalOCRSelection {
    @MainActor func pageContext(of block: MangaOCRBlock, in page: MangaOCRPageResult) -> MiningContextSelection {
        let current = includingAdjacentLines(of: block, in: page)
        guard let selectedIndex = page.blocks.firstIndex(of: block), sentence == block.text else {
            return .text(current.sentence, targetUTF16Location: current.utf16Offset)
        }
        let assignments = MangaOCRRegionBuilder.sentenceAssignments(page.blocks)
        let selectedGroup = assignments[selectedIndex].group
        var seen: Set<Int> = []
        var sentences: [MiningContextSentence] = []
        var currentIndex = 0
        for assignment in assignments {
            // Ruby annotations are not neighbouring sentences; keep one only when it is selected.
            guard assignment.group >= 0 || assignment.group == selectedGroup,
                  !assignment.sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(assignment.group).inserted else { continue }
            let isCurrent = assignment.group == selectedGroup
            if isCurrent { currentIndex = sentences.count }
            sentences.append(.init(id: "external-\(assignment.group)", text: assignment.sentence,
                targetUTF16Range: isCurrent ? NSRange(location: current.utf16Offset, length: text.utf16.count) : nil))
        }
        guard seen.contains(selectedGroup) else { return .text(current.sentence, targetUTF16Location: current.utf16Offset) }
        return MiningContextSelection(sentences: sentences, currentIndex: currentIndex)
    }

    /// Keep hit testing local to its box; expand only the immutable lookup/mining snapshot.
    nonisolated func includingAdjacentLines(of block: MangaOCRBlock, in page: MangaOCRPageResult) -> Self {
        guard sentence == block.text, let index = page.blocks.firstIndex(of: block),
              utf16Offset >= 0, utf16Offset <= sentence.utf16.count,
              text.utf16.count <= sentence.utf16.count - utf16Offset,
              (sentence as NSString).substring(with: NSRange(location: utf16Offset, length: text.utf16.count)) == text
        else { return self }
        let assignment = MangaOCRRegionBuilder.sentenceAssignments(page.blocks)[index]
        return Self(text: text, sentence: assignment.sentence, utf16Offset: assignment.offset + utf16Offset)
    }
}
