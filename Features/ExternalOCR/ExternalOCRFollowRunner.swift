import Foundation

/// Drain one recognition at a time; replacing the pending frame never cancels server work.
@MainActor
final class ExternalOCRFollowRunner {
    struct Key: Equatable {
        let session: UUID
        let frame: UInt64
    }

    private(set) var isRunning = false
    private var validKey: Key?
    private var pending: (@MainActor () async -> Void)?
    private let onRunningChange: (Bool) -> Void

    init(onRunningChange: @escaping (Bool) -> Void = { _ in }) {
        self.onRunningChange = onRunningChange
    }

    func offer(_ key: Key, operation: @escaping @MainActor () async -> Void) {
        validKey = key
        pending = operation
        guard !isRunning else { return }
        isRunning = true
        onRunningChange(true)
        Task { @MainActor in
            while let operation = pending {
                pending = nil
                await operation()
            }
            isRunning = false
            onRunningChange(false)
        }
    }

    func invalidate() {
        validKey = nil
        pending = nil
    }

    func isCurrent(_ key: Key) -> Bool {
        validKey == key
    }
}
