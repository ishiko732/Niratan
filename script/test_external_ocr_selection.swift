// test-sources: Features/ExternalOCR/ExternalOCRSelection.swift Features/Popup/MiningContextSelection.swift
import CoreGraphics
import Foundation

@main
struct ExternalOCRSelectionTests {
    static func main() {
        let repeated = "猫と猫"
        let second = ExternalOCRSelectionResolver.selection(in: repeated, from: 2, through: 2)
        assert(second == ExternalOCRSelection(text: "猫", sentence: repeated, utf16Offset: 2))
        let complex = "猫👨‍👩‍👧‍👦e\u{301}犬"
        let offsets = complex.indices.map { complex[..<$0].utf16.count }
        let result = ExternalOCRSelectionResolver.selection(in: complex, from: offsets[1], through: offsets[2])
        assert(result?.text == "👨‍👩‍👧‍👦e\u{301}")
        assert(result?.utf16Offset == 1)
        assert(ExternalOCRSelectionResolver.selection(in: complex, from: 2, through: 2) == nil)
        assert(ExternalOCRSelectionResolver.selection(in: "abc", from: -1, through: 0) == nil)
        let reversed = ExternalOCRSelectionResolver.selection(in: "縦書き", from: 2, through: 0)
        assert(reversed?.text == "縦書き")
        let mapped = ExternalOCRSelectionResolver.screenRect(normalized: CGRect(x: 0.25, y: 0.5, width: 0.1, height: 0.2), screenFrame: CGRect(x: -1000, y: 40, width: 800, height: 600))
        assert(mapped == CGRect(x: -800, y: 340, width: 80, height: 120))
        var mining = MiningContextSelection.text(second!.sentence, targetUTF16Location: second!.utf16Offset)
        mining.setCurrentTargetUTF16Length(second!.text.utf16.count)
        assert(mining.result.sentence == "猫と猫")
        assert(mining.result.currentSentence.targetUTF16Range == NSRange(location: 2, length: 1))
        print("External OCR selection and complete-sentence mining tests passed")
    }
}
