import Foundation

nonisolated enum ExternalOCRBlockReconciliation {
    /// Match each identical block once, preserving its panel even when reading order changes.
    static func retainedIndices<Block: Equatable>(previous: [Block], next: [Block]) -> [Int?] {
        var used: Set<Int> = []
        return next.map { block in
            guard let index = previous.indices.first(where: { !used.contains($0) && previous[$0] == block }) else {
                return nil
            }
            used.insert(index)
            return index
        }
    }
}
