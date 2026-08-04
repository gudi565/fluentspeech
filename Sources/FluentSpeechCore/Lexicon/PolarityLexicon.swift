import Foundation

// ARCHITECTURE.md §3.1 — the zero-risk bundled baseline: a hand-authored polarity wordlist
// (NOT derived from any copyrighted thesaurus; see provenance note in the JSON). When DLUT is
// user-imported, lookups fall through to DLUT first (richer), then this baseline.

public struct PolarityEntry: Sendable, Equatable {
    public enum Polarity: String, Sendable {
        case positive, negative, neutral
    }
    public let word: String
    public let polarity: Polarity
    public let intensity: Int        // 1–9
    public init(word: String, polarity: Polarity, intensity: Int) {
        self.word = word; self.polarity = polarity; self.intensity = intensity
    }
}

public struct PolarityLexicon: Sendable {
    public let entries: [String: PolarityEntry]
    public init(entries: [PolarityEntry]) {
        self.entries = Dictionary(uniqueKeysWithValues: entries.map { ($0.word, $0) })
    }

    public func lookup(_ word: String) -> PolarityEntry? { entries[word] }

    /// Mean intensity over a token list (0 if no lexicon hits) — feeds Scoring.engagement.
    public func meanIntensity(over tokens: [String]) -> Double {
        var sum = 0, n = 0
        for t in tokens {
            if let e = entries[t] { sum += e.intensity; n += 1 }
        }
        return n > 0 ? Double(sum) / Double(n) : 0
    }

    public static func loadBundled() -> PolarityLexicon {
        guard let url = Bundle.module.url(forResource: "polarity_handcurated", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["entries"] as? [[String: Any]] else {
            // Resource missing in a degraded environment — degrade to empty (offline report still works).
            return PolarityLexicon(entries: [])
        }
        let entries: [PolarityEntry] = raw.compactMap { row in
            guard let word = row["word"] as? String,
                  let pol = (row["polarity"] as? String).flatMap(PolarityEntry.Polarity.init(rawValue:)),
                  let intensity = row["intensity"] as? Int else { return nil }
            return PolarityEntry(word: word, polarity: pol, intensity: intensity)
        }
        return PolarityLexicon(entries: entries)
    }
}
