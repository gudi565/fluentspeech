import Foundation

// MARK: - Simhash (64-bit) for recall-biased near-duplicate sentence candidates

public enum Simhash64 {
    public static func hash(tokens: [String]) -> UInt64 {
        var v = [Int](repeating: 0, count: 64)
        for f in features(from: tokens) {
            let h = stableHash(f)
            for i in 0..<64 {
                if (h >> UInt64(i)) & 1 == 1 { v[i] += 1 } else { v[i] -= 1 }
            }
        }
        var out: UInt64 = 0
        for i in 0..<64 where v[i] > 0 { out |= 1 << UInt64(i) }
        return out
    }

    public static func hamming(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }

    static func features(from tokens: [String]) -> [String] {
        if tokens.count >= 2 {
            return (0..<tokens.count - 1).map { tokens[$0] + "\u{0}" + tokens[$0 + 1] }
        }
        // fallback: character bigrams for very short input
        return charBigrams(tokens.joined())
    }

    static func charBigrams(_ s: String) -> [String] {
        let chars = Array(s)
        guard chars.count >= 2 else { return chars.map { String($0) } }
        return (0..<chars.count - 1).map { String(chars[$0]) + String(chars[$0 + 1]) }
    }

    /// FNV-1a over UTF-8 — stable across processes (unlike String.hashValue).
    static func stableHash(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return h
    }
}

// MARK: - Character-level Levenshtein (per Unicode codepoint, punctuation stripped) for confirmation

public enum TextDistance {
    public static func normalize(_ s: String) -> String {
        String(s.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            if CharacterSet.alphanumerics.contains(scalar) || isCJK(scalar) { return scalar }
            return nil
        }.map { Character($0) })
    }

    public static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)      // CJK Unified Ideographs
            || (0x3400...0x4DBF).contains(v)      // CJK Extension A
            || (0x20000...0x2A6DF).contains(v)    // Extension B
            || (0xF900...0xFAFF).contains(v)      // Compatibility Ideographs
    }

    /// Similarity in [0,1] (1.0 = identical) over normalized strings.
    public static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(normalize(a)), y = Array(normalize(b))
        if x.isEmpty && y.isEmpty { return 1 }
        let denom = max(x.count, y.count)
        guard denom > 0 else { return 0 }
        return 1.0 - Double(levenshtein(x, y)) / Double(denom)
    }

    public static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        let m = a.count, n = b.count
        if m == 0 { return n }; if n == 0 { return m }
        var prev = Array(0...n)
        var curr = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[n]
    }
}

// MARK: - Sentence ring (recent linguistic sentences for repetition lookup)

public struct SentenceRing: Sendable {
    private var entries: [(hash: UInt64, segmentId: UUID, text: String)] = []
    public let capacity: Int
    public init(capacity: Int = 50) { self.capacity = capacity }

    public mutating func push(hash: UInt64, segmentId: UUID, text: String) {
        entries.append((hash, segmentId, text))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    public func candidates(near hash: UInt64, hammingThreshold: Int = 3) -> [(segmentId: UUID, text: String, hamming: Int)] {
        entries.compactMap { e in
            let h = Simhash64.hamming(e.hash, hash)
            return h <= hammingThreshold ? (e.segmentId, e.text, h) : nil
        }
    }
    public var count: Int { entries.count }
}

// MARK: - Two-stage repetition detector (Simhash recall → Levenshtein confirm)

public struct RepetitionDetector: Sendable {
    public let minContentTokens: Int      // ≥4 non-filler content tokens, else routed to Rule 1
    public let hammingThreshold: Int
    public let levenshteinConfirm: Double

    public init(minContentTokens: Int = 4, hammingThreshold: Int = 3, levenshteinConfirm: Double = 0.85) {
        self.minContentTokens = minContentTokens
        self.hammingThreshold = hammingThreshold
        self.levenshteinConfirm = levenshteinConfirm
    }

    public func evaluate(
        sentence: String,
        contentTokens: [String],
        hash: UInt64,
        ring: SentenceRing,
        sessionId: UUID,
        segmentId: UUID,
        timestampMs: Int64
    ) -> RuleTrigger? {
        guard contentTokens.count >= minContentTokens else { return nil }
        for c in ring.candidates(near: hash, hammingThreshold: hammingThreshold) {
            if TextDistance.similarity(sentence, c.text) >= levenshteinConfirm {
                return RuleTrigger(
                    sessionId: sessionId, segmentId: segmentId,
                    ruleKind: .repetition, severity: .med,
                    message: "这句话似乎已经说过了",
                    evidence: c.text, timestampMs: timestampMs
                )
            }
        }
        return nil
    }
}

/// Strip fillers/particles from a token list to get "content tokens" for the repetition gate.
public enum ContentTokens {
    public static func extract(_ atoms: [TokenAtom], fillerSet: FillerSet) -> [String] {
        atoms.map { $0.text }.filter { tok in
            !fillerSet.discourseFillers.contains(tok) && !fillerSet.particles.contains(tok) && tok != "对"
        }
    }
}
