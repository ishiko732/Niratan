// test-sources: Models/Manga.swift Features/Manga/OCR/MangaOCRTypes.swift Features/Manga/OCR/MangaOCRRegionBuilder.swift Features/ExternalOCR/ExternalOCRSelection.swift Features/ExternalOCR/ExternalOCRMiningContext.swift Features/Popup/MiningContextSelection.swift
import Foundation
import CoreGraphics

@main struct Tests {
    @MainActor static func main() {
        // Geometry and text from the supplied image: three detached vertical narration lines.
        let blocks = [
            MangaOCRBlock(box: CGRect(x: 223, y: 27, width: 40, height: 440), isVertical: true, text: "その迫力はホビーを越えた"),
            MangaOCRBlock(box: CGRect(x: 171, y: 27, width: 40, height: 325), isVertical: true, text: "正真正銘のスポーツ"),
            MangaOCRBlock(box: CGRect(x: 119, y: 27, width: 35, height: 147), isVertical: true, text: "である!!"),
            MangaOCRBlock(box: CGRect(x: 630, y: 27, width: 40, height: 500), isVertical: true, text: "別の説明!!")
        ]
        let page = MangaOCRPageResult(imageSize: CGSize(width: 1751, height: 1303), blocks: blocks)
        let selected = ExternalOCRSelection(text: "正真正銘", sentence: blocks[1].text, utf16Offset: 0)
        let context = selected.includingAdjacentLines(of: blocks[1], in: page)
        precondition(context.text == selected.text)
        precondition(context.sentence == "その迫力はホビーを越えた正真正銘のスポーツである!!")
        precondition(context.utf16Offset == blocks[0].text.utf16.count)
        var mining = MiningContextSelection.text(context.sentence, targetUTF16Location: context.utf16Offset)
        mining.setCurrentTargetUTF16Length(context.text.utf16.count)
        precondition(mining.result.sentence == context.sentence)
        precondition(mining.result.currentSentence.targetUTF16Range == NSRange(location: context.utf16Offset, length: 4))
        // Horizontal text, repeated word, and a supplementary Unicode scalar before the selected word.
        let horizontal = [
            MangaOCRBlock(box: CGRect(x: 0, y: 0, width: 180, height: 30), isVertical: false, text: "猫😀と猫"),
            MangaOCRBlock(box: CGRect(x: 0, y: 40, width: 180, height: 30), isVertical: false, text: "を見ている。"),
            MangaOCRBlock(box: CGRect(x: 0, y: 200, width: 180, height: 30), isVertical: false, text: "別の猫。")
        ]
        let hPage = MangaOCRPageResult(imageSize: CGSize(width: 500, height: 500), blocks: horizontal)
        let h = ExternalOCRSelection(text: "猫", sentence: horizontal[0].text, utf16Offset: 4).includingAdjacentLines(of: horizontal[0], in: hPage)
        precondition(h.sentence == "猫😀と猫を見ている。" && h.utf16Offset == 4)
        precondition(selected.includingAdjacentLines(of: blocks[1], in: .init(imageSize: page.imageSize, blocks: [])) == selected)
        let invalid = ExternalOCRSelection(text: "別", sentence: blocks[1].text, utf16Offset: 0)
        precondition(invalid.includingAdjacentLines(of: blocks[1], in: page) == invalid)
        precondition(selected.sentence == blocks[1].text) // Original selection/copy stays local.
        var pageContext = selected.pageContext(of: blocks[1], in: page)
        precondition(!pageContext.canAddPrevious && pageContext.canAddNext)
        precondition(pageContext.result.sentence == context.sentence)
        pageContext.addNext()
        precondition(pageContext.result.sentence == context.sentence + "\n別の説明!!")
        pageContext.removeNext()
        precondition(pageContext.result.sentence == context.sentence)
        let repeatedBlocks = (0..<3).map { index in
            MangaOCRBlock(box: CGRect(x: 0, y: index * 200, width: 100, height: 30), isVertical: false, text: "同じ猫。")
        }
        let repeatedPage = MangaOCRPageResult(imageSize: CGSize(width: 500, height: 700), blocks: repeatedBlocks)
        let target = ExternalOCRSelection(text: "猫", sentence: "同じ猫。", utf16Offset: 2)
        var neighbours = target.pageContext(of: repeatedBlocks[1], in: repeatedPage)
        precondition(neighbours.canAddPrevious && neighbours.canAddNext)
        precondition(neighbours.sentences.count == 3)
        neighbours.addPrevious(); neighbours.addNext()
        precondition(neighbours.result.sentences.count == 3 && neighbours.result.currentSentenceIndex == 1)
        precondition(neighbours.result.currentSentence.targetUTF16Range == NSRange(location: 2, length: 1))
        neighbours.removePrevious(); neighbours.removeNext()
        precondition(neighbours.result.sentence == "同じ猫。")
        print("PASS: screenshot-derived vertical context, separate paragraph, horizontal context, repeated text, UTF-16 and mining snapshot")
    }
}
