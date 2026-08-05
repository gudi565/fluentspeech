//! Port of `FluentSpeechCore/Analysis/VagueWordEngine.swift`.
//!
//! ARCHITECTURE.md §7 — local, no LLM. Detects vague words and suggests precise alternatives,
//! backed by a hand-curated vague→precise map. All entries are authored from general linguistic
//! knowledge, NOT derived from any copyrighted thesaurus (see repo provenance note).
//!
//! Matching runs over the token stream via [`AdjacencyMerger`] (payload = the suggestion list), so
//! a multi-char vague term that the tokenizer splits into single chars (e.g. 厉害 → 厉 + 害 under
//! [`crate::tokenizer::CharTokenizer`]) is REASSEMBLED by the trie before being reported. This is
//! the same atom-never-split / greedy-longest adjacency merge used by the filler matcher.

use crate::tokenizer::{AdjacencyMerger, Token, Tokenizer};

// ---- Match output (Swift: `VagueMatch`) ----

/// One detected vague span plus its precise-alternative suggestions.
/// (Swift: `struct VagueMatch { text, startOffset, endOffset, suggestions }`.)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VagueMatch {
    pub text: String,
    pub start_offset: usize,
    pub end_offset: usize,
    pub suggestions: Vec<String>,
}

impl VagueMatch {
    pub fn new(
        text: impl Into<String>,
        start_offset: usize,
        end_offset: usize,
        suggestions: Vec<String>,
    ) -> Self {
        Self {
            text: text.into(),
            start_offset,
            end_offset,
            suggestions,
        }
    }
}

// ---- Engine (Swift: `struct VagueWordEngine`) ----

/// Vague-word detector backed by a `(vague word → precise alternatives)` map. The map is fed to
/// an [`AdjacencyMerger<Vec<String>>`] (payload = suggestions), and [`VagueWordEngine::find`]
/// reports every merged span whose payload is present.
///
/// `map` is stored as an ordered `Vec<(String, Vec<String>)>` rather than Swift's
/// `[String: [String]]` so iteration order is deterministic; content mirrors the Swift map
/// faithfully (see [`VagueWordEngine::curated_map`]).
pub struct VagueWordEngine {
    pub map: Vec<(String, Vec<String>)>,
    merger: AdjacencyMerger<Vec<String>>,
}

impl VagueWordEngine {
    /// Build from a vague→precise map using the default [`crate::tokenizer::CharTokenizer`] (P0
    /// tokenizer; the P1 production tokenizer is `jieba-rs`, swappable via
    /// [`VagueWordEngine::with_tokenizer`]). (Swift: `init(map:)`.)
    pub fn new(map: Vec<(String, Vec<String>)>) -> Self {
        let merger = AdjacencyMerger::new_with_char(&map);
        Self { map, merger }
    }

    /// Build with an arbitrary [`Tokenizer`]. The SAME tokenizer is used to tokenize each lexicon
    /// entry as will be used on the live stream, so stream/entry tokenization agrees (this is the
    /// `AdjacencyMerger` contract).
    pub fn with_tokenizer<T: Tokenizer + ?Sized>(
        map: Vec<(String, Vec<String>)>,
        tokenizer: &T,
    ) -> Self {
        let merger = AdjacencyMerger::new(&map, tokenizer);
        Self { map, merger }
    }

    /// Convenience: the hand-curated vague→precise map (zero-risk baseline; no imported lexicon).
    /// (Swift: `init()` → `self.init(map: VagueWordEngine.curated)`.)
    pub fn curated() -> Self {
        Self::new(
            Self::curated_map()
                .iter()
                .map(|(k, v)| (k.to_string(), v.iter().map(|s| s.to_string()).collect()))
                .collect(),
        )
    }

    /// Curated vague→precise suggestions (representative; extend freely). Mirrors
    /// `VagueWordEngine.curated` in `VagueWordEngine.swift` entry-for-entry, in source order.
    pub fn curated_map() -> &'static [(&'static str, &'static [&'static str])] {
        &[
            ("想", &["渴望", "期待", "向往"]),
            ("很多", &["大量", "海量", "充裕"]),
            ("厉害", &["强大", "高效", "出色"]),
            ("普通", &["传统", "常规", "一般"]),
            ("实时", &["即时", "当下", "此刻"]),
            ("好", &["出色", "优异", "妥当"]),
            ("不错", &["良好", "可圈可点", "扎实"]),
            ("东西", &["物件", "产物", "内容"]),
            ("搞", &["构建", "完成", "处理"]),
            ("做", &["构建", "实现", "产出"]),
            ("弄", &["处理", "完成", "整理"]),
            ("非常", &["极其", "格外", "尤为"]),
            ("特别", &["格外", "尤为", "显著"]),
            ("感觉", &["认为", "判断", "体察"]),
            ("大概", &["约莫", "大致", "接近"]),
            ("可能", &["或许", "想必", "大概率"]),
            ("一些", &["若干", "数个", "少量"]),
            ("好的方面", &["优势", "长处", "亮点"]),
        ]
    }

    /// Find every vague-word match in a pre-tokenized stream. (Swift: `find(in atoms:)`.)
    pub fn find(&self, atoms: &[Token]) -> Vec<VagueMatch> {
        self.merger
            .merge(atoms)
            .into_iter()
            .filter_map(|m| {
                // `guard let sugg = m.payload else { return nil }` — passthrough atoms carry no
                // payload and are dropped (Swift `compactMap`).
                let suggestions = m.payload?;
                Some(VagueMatch {
                    text: m.text,
                    start_offset: m.start_offset,
                    end_offset: m.end_offset,
                    suggestions,
                })
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tokenizer::atoms_of;

    /// Mirror of `FillerAndVagueTests.testVagueWordSuggestions`.
    ///
    /// Under [`CharTokenizer`], both the lexicon entry and the stream split 厉害/普通 into single
    /// chars; the adjacency-merge trie reassembles them, so both vague terms are detected and
    /// 普通 suggests 常规.
    #[test]
    fn vague_word_suggestions() {
        let engine = VagueWordEngine::new(vec![
            (
                "厉害".to_string(),
                vec!["强大".to_string(), "高效".to_string()],
            ),
            (
                "普通".to_string(),
                vec!["常规".to_string(), "传统".to_string()],
            ),
        ]);
        let atoms = atoms_of("这个产品很厉害，但设计很普通。");
        let matches = engine.find(&atoms);
        let originals: Vec<&str> = matches.iter().map(|m| m.text.as_str()).collect();
        assert!(originals.contains(&"厉害"), "got {:?}", originals);
        assert!(originals.contains(&"普通"), "got {:?}", originals);
        // 普通 → [常规, 传统]; 常规 must be among the suggestions.
        let putong = matches
            .iter()
            .find(|m| m.text == "普通")
            .expect("普通 matched");
        assert!(
            putong.suggestions.contains(&"常规".to_string()),
            "got {:?}",
            putong.suggestions
        );
    }

    /// Adjacency-merge reassembly in the vague-word context: a multi-char entry reassembles from
    /// split single-char tokens. Atoms are never split — only whole-atom concatenation matches —
    /// so the four-char entry 好的方面 is rebuilt from 好/的/方/面 and reported with its payload.
    /// (Companion to the filler/trie reassembly tests; here exercising [`VagueWordEngine`].)
    #[test]
    fn adjacency_merge_reassembles_split_entry() {
        let engine = VagueWordEngine::new(vec![(
            "好的方面".to_string(),
            vec!["优势".to_string(), "长处".to_string()],
        )]);
        // CharTokenizer splits both the entry and the stream char-by-char; the trie rebuilds it.
        let atoms = atoms_of("我们要谈好的方面，不谈坏的。");
        let matches = engine.find(&atoms);
        let hit = matches
            .iter()
            .find(|m| m.text == "好的方面")
            .expect("好的方面 should reassemble from split tokens");
        assert_eq!(
            hit.suggestions,
            vec!["优势".to_string(), "长处".to_string()]
        );
        // Offsets point at the reassembled span (char indices, exclusive end).
        let start = atoms
            .windows(4)
            .position(|w| w.iter().map(|t| t.text.as_str()).collect::<String>() == "好的方面")
            .unwrap();
        assert_eq!(hit.start_offset, atoms[start].start_offset);
        assert_eq!(hit.end_offset, atoms[start + 3].end_offset);
    }

    /// The curated map mirrors the Swift source entry-for-entry (18 entries, source order).
    #[test]
    fn curated_map_mirrors_swift() {
        let map = VagueWordEngine::curated_map();
        assert_eq!(map.len(), 18);
        // Spot-check a few entries against VagueWordEngine.swift.
        assert_eq!(
            map.iter().find(|(k, _)| *k == "厉害").map(|(_, v)| *v),
            Some(&["强大", "高效", "出色"][..])
        );
        assert_eq!(
            map.iter().find(|(k, _)| *k == "普通").map(|(_, v)| *v),
            Some(&["传统", "常规", "一般"][..])
        );
        // Multi-char entry at the tail — the case that exercises adjacency reassembly.
        assert_eq!(
            map.iter().find(|(k, _)| *k == "好的方面").map(|(_, v)| *v),
            Some(&["优势", "长处", "亮点"][..])
        );
    }

    /// `VagueWordEngine::curated()` detects vague terms in a real sentence via reassembly.
    #[test]
    fn curated_engine_detects_in_sentence() {
        let engine = VagueWordEngine::curated();
        let atoms = atoms_of("这个东西很好，但感觉有点普通。");
        let matches = engine.find(&atoms);
        let texts: Vec<&str> = matches.iter().map(|m| m.text.as_str()).collect();
        // 东西, 好, 感觉, 普通 are all curated vague terms and should all be detected.
        assert!(texts.contains(&"东西"), "got {:?}", texts);
        assert!(texts.contains(&"好"), "got {:?}", texts);
        assert!(texts.contains(&"感觉"), "got {:?}", texts);
        assert!(texts.contains(&"普通"), "got {:?}", texts);
    }

    /// A span that is NOT in the map produces no match — passthrough atoms are dropped by `find`.
    #[test]
    fn non_vague_span_produces_no_match() {
        let engine = VagueWordEngine::new(vec![("厉害".to_string(), vec!["强大".to_string()])]);
        let atoms = atoms_of("今天天气不错");
        let matches = engine.find(&atoms);
        assert!(matches.is_empty(), "got {:?}", matches);
    }
}
