import Foundation

// ARCHITECTURE.md §6.2 Rule 6 — the contradiction prompt sees ALL claims in the ring, so a
// minute-2 claim is still visible at minute 12. Each claim ≤80 chars; fingerprint = the segment's
// first linguistic sentence (or the whole segment if short).

public struct SessionClaimRing: Sendable {
    private var claims: [SessionClaim] = []
    public let capacity: Int
    public init(capacity: Int = 30) { self.capacity = capacity }

    public mutating func push(_ claim: SessionClaim) {
        claims.append(claim)
        if claims.count > capacity { claims.removeFirst(claims.count - capacity) }
    }

    public var all: [SessionClaim] { claims }

    /// ≤80-char fingerprint extracted from a segment.
    public static func fingerprint(for segment: TranscriptSegment) -> String {
        let text = segment.effectiveText
        let first = LinguisticSentences.first(in: text) ?? text
        return String(first.prefix(80))
    }
}
