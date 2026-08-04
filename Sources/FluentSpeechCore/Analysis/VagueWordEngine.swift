import Foundation

// ARCHITECTURE.md §7 — local, no LLM. Detects vague words and suggests precise alternatives,
// backed by the emotion lexicon when available and a hand-curated map otherwise.
// All entries are authored from general linguistic knowledge, NOT derived from any copyrighted
// thesaurus (see repo provenance note).

public struct VagueMatch: Sendable, Hashable {
    public let text: String
    public let startOffset: Int
    public let endOffset: Int
    public let suggestions: [String]
    public init(text: String, startOffset: Int, endOffset: Int, suggestions: [String]) {
        self.text = text; self.startOffset = startOffset; self.endOffset = endOffset; self.suggestions = suggestions
    }
}

public struct VagueWordEngine: Sendable {
    public let map: [String: [String]]
    private let merger: AdjacencyMerger<[String]>   // payload = suggestions

    public init(map: [String: [String]]) {
        self.map = map
        self.merger = AdjacencyMerger(entries: map.map { (word: $0.key, payload: $0.value) })
    }

    /// Convenience: the hand-curated vague→precise map (zero-risk baseline; no imported lexicon).
    public init() { self.init(map: VagueWordEngine.curated) }

    /// Curated vague→precise suggestions (representative; extend freely).
    public static let curated: [String: [String]] = [
        "想": ["渴望", "期待", "向往"],
        "很多": ["大量", "海量", "充裕"],
        "厉害": ["强大", "高效", "出色"],
        "普通": ["传统", "常规", "一般"],
        "实时": ["即时", "当下", "此刻"],
        "好": ["出色", "优异", "妥当"],
        "不错": ["良好", "可圈可点", "扎实"],
        "东西": ["物件", "产物", "内容"],
        "搞": ["构建", "完成", "处理"],
        "做": ["构建", "实现", "产出"],
        "弄": ["处理", "完成", "整理"],
        "非常": ["极其", "格外", "尤为"],
        "特别": ["格外", "尤为", "显著"],
        "感觉": ["认为", "判断", "体察"],
        "大概": ["约莫", "大致", "接近"],
        "可能": ["或许", "想必", "大概率"],
        "一些": ["若干", "数个", "少量"],
        "好的方面": ["优势", "长处", "亮点"],
    ]

    public func find(in atoms: [TokenAtom]) -> [VagueMatch] {
        merger.merge(atoms).compactMap { m in
            guard let sugg = m.payload else { return nil }
            return VagueMatch(text: m.text, startOffset: m.startOffset, endOffset: m.endOffset, suggestions: sugg)
        }
    }
}
