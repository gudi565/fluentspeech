import Foundation
import NaturalLanguage

// MARK: - Word-level atoms (the atom of truth; never split by downstream tries)

public struct TokenAtom: Sendable, Hashable {
    public let text: String
    public let startOffset: Int
    public let endOffset: Int
    public init(text: String, startOffset: Int, endOffset: Int) {
        self.text = text; self.startOffset = startOffset; self.endOffset = endOffset
    }
}

public enum Tokenizer {
    /// Word-level atoms via `NLTokenizer(.word)`. Whitespace-only atoms are dropped.
    public static func atoms(of text: String) -> [TokenAtom] {
        var out: [TokenAtom] = []
        let t = NLTokenizer(unit: .word)
        t.string = text
        t.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let piece = String(text[range])
            if !piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let lo = text.distance(from: text.startIndex, to: range.lowerBound)
                let hi = text.distance(from: text.startIndex, to: range.upperBound)
                out.append(TokenAtom(text: piece, startOffset: lo, endOffset: hi))
            }
            return true
        }
        return out
    }
}

public enum LinguisticSentences {
    /// Sentence boundaries via `NLTokenizer(.sentence)` — fixes the "30s window = one run-on" bug.
    public static func all(in text: String) -> [String] {
        var out: [String] = []
        let t = NLTokenizer(unit: .sentence)
        t.string = text
        t.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            out.append(String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines))
            return true
        }
        return out.filter { !$0.isEmpty }
    }
    public static func first(in text: String) -> String? { all(in: text).first }
}

// MARK: - Token-sequence trie for the adjacency-merge overlay
//
// Per ARCHITECTURE.md §3.4: NLTokenizer tokens are ATOMS and are never split. The trie walks the
// token stream and merges ADJACENT tokens whose concatenation EXACTLY equals a lexicon entry.
// Greedy longest-match; leftmost tie-break. An automaton hit can never split an atom.

final class TokenTrieBox<Payload> {
    fileprivate final class Node {
        var children: [String: Node] = [:]
        var payload: Payload?
    }
    fileprivate let root = Node()
    /// Populated only during `insert` (build phase); frozen thereafter → safe to share across threads.
    func insert(_ tokens: [String], _ payload: Payload) {
        guard !tokens.isEmpty else { return }
        var node = root
        for tk in tokens {
            if let next = node.children[tk] { node = next }
            else { let next = Node(); node.children[tk] = next; node = next }
        }
        node.payload = payload
    }
    /// Longest matching token-sequence starting at `index`. Returns span length + payload.
    func longestMatch(_ tokens: [String], at index: Int) -> (length: Int, payload: Payload)? {
        var node = root
        var best: (length: Int, payload: Payload)?
        var i = index
        while i < tokens.count, let next = node.children[tokens[i]] {
            node = next
            i += 1
            if let p = node.payload { best = (i - index, p) }
        }
        return best
    }
}

public struct MergedAtom<Payload>: @unchecked Sendable {
    public let text: String
    public let startOffset: Int
    public let endOffset: Int
    public let payload: Payload?
    public let atomCount: Int
    public init(text: String, startOffset: Int, endOffset: Int, payload: Payload?, atomCount: Int) {
        self.text = text; self.startOffset = startOffset; self.endOffset = endOffset
        self.payload = payload; self.atomCount = atomCount
    }
}

/// Builds a token-sequence trie from `(word, payload)` entries (each entry tokenized with the SAME
/// `NLTokenizer(.word)` so stream/entry tokenization agrees), then merges a live token stream.
public struct AdjacencyMerger<Payload>: @unchecked Sendable {
    private let box: TokenTrieBox<Payload>

    public init(entries: [(word: String, payload: Payload)]) {
        let b = TokenTrieBox<Payload>()
        for (word, payload) in entries {
            // Insert the entry tokenized with the SAME NLTokenizer so stream/entry tokenization agrees.
            let toks = Tokenizer.atoms(of: word).map { $0.text }
            if !toks.isEmpty { b.insert(toks, payload) }
            // ALSO insert the entry as a single literal token, so a match still succeeds when the
            // stream tokenizes the whole word as one token (robust to NLTokenizer variance).
            let literal = String(word.filter { !$0.isWhitespace })
            if !literal.isEmpty && toks != [literal] { b.insert([literal], payload) }
        }
        self.box = b
    }

    public func merge(_ atoms: [TokenAtom]) -> [MergedAtom<Payload>] {
        var out: [MergedAtom<Payload>] = []
        let texts = atoms.map { $0.text }
        var i = 0
        while i < atoms.count {
            if let m = box.longestMatch(texts, at: i) {
                let end = i + m.length
                let combined = texts[i..<end].joined()
                out.append(MergedAtom(
                    text: combined,
                    startOffset: atoms[i].startOffset,
                    endOffset: atoms[end - 1].endOffset,
                    payload: m.payload,
                    atomCount: m.length
                ))
                i = end
            } else {
                let a = atoms[i]
                out.append(MergedAtom(text: a.text, startOffset: a.startOffset, endOffset: a.endOffset, payload: nil, atomCount: 1))
                i += 1
            }
        }
        return out
    }
}
