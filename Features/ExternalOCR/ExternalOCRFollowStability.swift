import Foundation

nonisolated struct ExternalOCRFollowStability {
    struct Candidate {
        let revision: UInt64
        let fingerprint: ExternalOCRFrameFingerprint
    }

    private(set) var revision: UInt64 = 0
    private(set) var candidateFingerprint: ExternalOCRFrameFingerprint?
    private let stableDuration: TimeInterval
    private var candidateSince: TimeInterval = 0
    private var offered = false

    init(stableDuration: TimeInterval = 0.6) {
        precondition(stableDuration.isFinite && stableDuration >= 0)
        self.stableDuration = stableDuration
    }

    /// Compare against the fixed candidate, so gradual motion cannot appear stable.
    @discardableResult
    mutating func observe(_ fingerprint: ExternalOCRFrameFingerprint, at time: TimeInterval) -> Bool {
        guard candidateFingerprint == nil || fingerprint.differs(from: candidateFingerprint!) else { return false }
        revision += 1
        candidateFingerprint = fingerprint
        candidateSince = time
        offered = false
        return true
    }

    mutating func ready(at time: TimeInterval) -> Candidate? {
        guard !offered, let fingerprint = candidateFingerprint,
              time - candidateSince >= stableDuration else { return nil }
        offered = true
        return Candidate(revision: revision, fingerprint: fingerprint)
    }

    mutating func reset() {
        revision += 1
        candidateFingerprint = nil
        offered = false
    }
}
