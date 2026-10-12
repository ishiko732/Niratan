// test-sources: Features/Manga/OCR/MangaOCRTypes.swift Features/ExternalOCR/ExternalOCRSelection.swift Features/ExternalOCR/ExternalOCRFollowRunner.swift Features/Popup/MiningContextSelection.swift
import CoreGraphics
import Foundation

@main struct ExternalOCRContextSnapshotTests {
    @MainActor static func main() async {
        var currentPage = MangaOCRPageResult(imageSize: CGSize(width: 300, height: 500), blocks: [
            MangaOCRBlock(box: CGRect(x: 10, y: 20, width: 40, height: 200), isVertical: true, text: "猫と猫が漫画を読む。")
        ])
        let selected = ExternalOCRSelectionResolver.selection(in: currentPage.blocks[0].text, from: 2, through: 2)!
        var miningDraft = MiningContextSelection.text(selected.sentence, targetUTF16Location: selected.utf16Offset)
        miningDraft.setCurrentTargetUTF16Length(selected.text.utf16.count)
        let confirmedContext = miningDraft.result
        let runner = ExternalOCRFollowRunner()
        let session = UUID()
        var completions = 0
        runner.offer(.init(session: session, frame: 1)) {
            currentPage.blocks[0].text = "次のページには犬がいる。"
            completions += 1
        }
        while runner.isRunning { await Task.yield() }
        runner.offer(.init(session: session, frame: 2)) {
            currentPage.blocks = [MangaOCRBlock(box: CGRect(x: 100, y: 40, width: 80, height: 300),
                isVertical: false, text: "最後のページに移動した。")]
            completions += 1
        }
        while runner.isRunning { await Task.yield() }
        precondition(completions == 2 && currentPage.blocks[0].text == "最後のページに移動した。")
        precondition(selected.text == "猫" && selected.sentence == "猫と猫が漫画を読む。" && selected.utf16Offset == 2)
        precondition(miningDraft.result.sentence == "猫と猫が漫画を読む。")
        precondition(miningDraft.result.currentSentence.targetUTF16Range == NSRange(location: 2, length: 1))
        precondition(confirmedContext.sentence == "猫と猫が漫画を読む。")
        precondition(confirmedContext.currentSentence.targetUTF16Range == NSRange(location: 2, length: 1))
        // Editing the open draft cannot rewrite an already captured mining result either.
        miningDraft.setCurrentTargetUTF16Length(2)
        precondition(confirmedContext.currentSentence.targetUTF16Range == NSRange(location: 2, length: 1))
        print("PASS: follow page replacements preserve selected sentence, draft, and captured mining result")
    }
}
