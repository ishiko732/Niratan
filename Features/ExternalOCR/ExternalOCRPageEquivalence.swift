import CoreGraphics
import Foundation

nonisolated enum ExternalOCRPageEquivalence {
    static func matches(
        reference: MangaOCRPageResult,
        signature: String,
        candidate: MangaOCRPageResult,
        candidateSignature: String
    ) -> Bool {
        guard !signature.isEmpty, signature == candidateSignature,
              reference.imageSize == candidate.imageSize,
              reference.imageSize.width.isFinite, reference.imageSize.height.isFinite,
              reference.imageSize.width > 0, reference.imageSize.height > 0,
              !reference.blocks.isEmpty, reference.blocks.count == candidate.blocks.count else { return false }
        return zip(reference.blocks, candidate.blocks).allSatisfy { lhs, rhs in
            guard !lhs.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  lhs.text == rhs.text, lhs.isVertical == rhs.isVertical,
                  lhs.lineTexts == rhs.lineTexts, rectanglesMatch(lhs.box, rhs.box) else { return false }
            switch (lhs.lineBoxes, rhs.lineBoxes) {
            case (nil, nil): return true
            case let (.some(left), .some(right)):
                guard left.count == right.count else { return false }
                if let texts = lhs.lineTexts, texts.count != left.count { return false }
                return zip(left, right).allSatisfy(rectanglesMatch)
            default: return false
            }
        }
    }

    private static func rectanglesMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        let left = [lhs.origin.x, lhs.origin.y, lhs.width, lhs.height, lhs.minX, lhs.minY, lhs.maxX, lhs.maxY]
        let right = [rhs.origin.x, rhs.origin.y, rhs.width, rhs.height, rhs.minX, rhs.minY, rhs.maxX, rhs.maxY]
        guard left.allSatisfy(\.isFinite), right.allSatisfy(\.isFinite),
              lhs.width > 0, lhs.height > 0, rhs.width > 0, rhs.height > 0 else { return false }
        return zip([lhs.minX, lhs.minY, lhs.maxX, lhs.maxY], [rhs.minX, rhs.minY, rhs.maxX, rhs.maxY])
            .allSatisfy { abs($0 - $1) <= 2 }
    }
}
