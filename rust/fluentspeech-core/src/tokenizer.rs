//! Shared tokenization + adjacency-merge infrastructure.
//!
//! Port of `FluentSpeechCore/Analysis/Tokenizer.swift` (the `TokenAtom` / `Tokenizer` /
//! `AdjacencyMerger` parts). This module HOSTS the shared `Token` / `Tokenizer` trait /
//! `CharTokenizer` / `JiebaTokenizer` / `AdjacencyMerger<Payload>` so that `fillers.rs` and
//! `vague_word.rs` can both `use crate::tokenizer::{...}` without a circular dependency.
//!
//! `JiebaTokenizer` is the production `NLTokenizer(.word)` substitute, backed by `jieba-rs`
//! (CJK word segmentation + Latin word splitting). Offsets are char-based (jieba-rs advances its
//! token offsets by `chars().count()`) so the rest of the pipeline — highlighting, silence maps,
//! `MergedAtom` spans — keeps speaking the same offset language as [`CharTokenizer`].
//! Whitespace and punctuation tokens are dropped (matching `NLTokenizer(.word)` which emits
//! only word tokens).
//!
//! [`CharTokenizer`] is retained as a deterministic char-level fallback for tests that need
//! atom-of-truth granularity without depending on the jieba dict.
//!
//! Per ARCHITECTURE.md §3.4: tokens are ATOMS and are never split. The trie walks the token stream
//! and merges ADJACENT tokens whose concatenation EXACTLY equals a lexicon entry. Greedy
//! longest-match; leftmost tie-break. An automaton hit can never split an atom.

use std::collections::HashMap;
#[cfg(not(target_arch = "wasm32"))]
use std::sync::OnceLock;

#[cfg(not(target_arch = "wasm32"))]
use jieba_rs::{Jieba, TokenizeMode};

// ---- Word-level atoms (Swift: `TokenAtom`) ----

/// A word-level atom — the atom of truth; never split by downstream tries.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Token {
    pub text: String,
    pub start_offset: usize,
    pub end_offset: usize,
}

impl Token {
    pub fn new(text: impl Into<String>, start_offset: usize, end_offset: usize) -> Self {
        Self {
            text: text.into(),
            start_offset,
            end_offset,
        }
    }
}

/// Word-level atom producer. (Swift: the `Tokenizer` enum with `atoms(of:)`.)
pub trait Tokenizer {
    fn atoms(&self, text: &str) -> Vec<Token>;
}

/// The production word tokenizer for the CURRENT target.
///
/// Native (macOS / Tauri): [`JiebaTokenizer`] (jieba-rs real CJK word segmentation).
/// wasm32 (the web build): [`CharTokenizer`] — jieba-rs's `include-flate` dependency compiles
/// zstd C via `cc`, which needs a wasm-capable clang (wasi-sdk) absent from this build machine.
/// `CharTokenizer` is pure Rust, and the [`AdjacencyMerger`] reassembles multi-char lexicon
/// entries from char atoms (and also registers each entry as a single literal token), so filler /
/// vague-word DETECTION is equivalent; only the standalone word-token granularity differs.
///
/// Analyzers tokenize the live stream AND each lexicon entry with this SAME tokenizer, so
/// stream/entry tokenization always agrees (the `AdjacencyMerger` contract).
#[cfg(not(target_arch = "wasm32"))]
pub type DefaultTokenizer = JiebaTokenizer;
/// wasm32 [`DefaultTokenizer`] — see the native docs above.
#[cfg(target_arch = "wasm32")]
pub type DefaultTokenizer = CharTokenizer;

/// Convenience free function mirroring Swift's `Tokenizer.atoms(of:)`, using the production
/// [`DefaultTokenizer`] (jieba native, char-level on wasm). Pass [`CharTokenizer`] explicitly when
/// a test needs deterministic char-level atoms regardless of target.
pub fn atoms_of(text: &str) -> Vec<Token> {
    DefaultTokenizer::default().atoms(text)
}

/// Char-level tokenizer (the pure-Rust `NLTokenizer(.word)` substitute):
/// - consecutive ASCII letters → a single Latin token (`so`, `basically`);
/// - each CJK / other non-whitespace non-punctuation char → its own atom;
/// - whitespace + punctuation dropped.
///
/// Grouping ASCII letters keeps English code-switching fillers intact while CJK is split per-char
/// so the adjacency-merge trie can reassemble multi-char discourse fillers (然后/其实/然后就是).
pub struct CharTokenizer;

impl CharTokenizer {
    pub const fn new() -> Self {
        Self
    }
}

impl Default for CharTokenizer {
    fn default() -> Self {
        Self
    }
}

impl Tokenizer for CharTokenizer {
    fn atoms(&self, text: &str) -> Vec<Token> {
        let mut out: Vec<Token> = Vec::new();
        let mut idx = 0usize; // char-based offset
        let mut word: Option<(usize, String)> = None;
        for c in text.chars() {
            if c.is_whitespace() {
                if let Some((start, w)) = word.take() {
                    out.push(Token::new(w, start, idx));
                }
                idx += 1;
                continue;
            }
            if c.is_ascii_alphabetic() {
                match &mut word {
                    Some((_, w)) => w.push(c),
                    None => word = Some((idx, String::from(c))),
                }
            } else {
                if let Some((start, w)) = word.take() {
                    out.push(Token::new(w, start, idx));
                }
                if !is_punctuation(c) {
                    out.push(Token::new(c.to_string(), idx, idx + 1));
                }
            }
            idx += 1;
        }
        if let Some((start, w)) = word {
            out.push(Token::new(w, start, idx));
        }
        out
    }
}

/// jieba-rs-backed word tokenizer — the production `NLTokenizer(.word)` substitute. NATIVE ONLY
/// (see [`DefaultTokenizer`]); on wasm32 the analyzers fall back to [`CharTokenizer`].
///
/// CJK is segmented into real words (然后/这个/东西 as single atoms instead of char-split), and
/// Latin runs come out as words. Whitespace- and punctuation-only tokens are dropped (matching
/// `NLTokenizer(.word)`). **Offsets are char-based**: jieba-rs advances its `Token.start/end` by
/// `word.chars().count()`, so they already speak the same char-offset coordinate system as
/// [`CharTokenizer`] — highlighting / silence maps / `MergedAtom` spans line up directly.
///
/// The [`Jieba`] dict load is ~10 ms, so it is memoized in a process-global [`OnceLock`].
#[cfg(not(target_arch = "wasm32"))]
pub struct JiebaTokenizer;

#[cfg(not(target_arch = "wasm32"))]
impl JiebaTokenizer {
    pub const fn new() -> Self {
        Self
    }

    fn jieba() -> &'static Jieba {
        static JIEBA: OnceLock<Jieba> = OnceLock::new();
        JIEBA.get_or_init(Jieba::new)
    }
}

#[cfg(not(target_arch = "wasm32"))]
impl Default for JiebaTokenizer {
    fn default() -> Self {
        Self
    }
}

#[cfg(not(target_arch = "wasm32"))]
impl Tokenizer for JiebaTokenizer {
    fn atoms(&self, text: &str) -> Vec<Token> {
        let jieba = Self::jieba();
        // jieba's `Token.start/end` are already CHAR offsets (it advances by
        // `word.chars().count()`), so they speak the same coordinate system as CharTokenizer —
        // no byte→char translation needed.
        let mut out: Vec<Token> = Vec::new();
        for t in jieba.tokenize(text, TokenizeMode::Default, false) {
            // Drop whitespace/punctuation-only tokens (CharTokenizer parity).
            if t.word
                .chars()
                .all(|c| c.is_whitespace() || is_punctuation(c))
            {
                continue;
            }
            out.push(Token::new(t.word, t.start, t.end));
        }
        out
    }
}

fn is_punctuation(c: char) -> bool {
    if c.is_ascii_punctuation() {
        return true;
    }
    matches!(
        c,
        '，' | '。'
            | '！'
            | '？'
            | '、'
            | '；'
            | '：'
            | '“'
            | '”'
            | '‘'
            | '’'
            | '（'
            | '）'
            | '【'
            | '】'
            | '《'
            | '》'
            | '「'
            | '」'
            | '『'
            | '』'
            | '…'
            | '—'
            | '－'
            | '·'
            | '～'
            | '〈'
            | '〉'
    )
}

// ---- Token-sequence trie (Swift: `TokenTrieBox`) ----

struct TrieNode<Payload> {
    children: HashMap<String, TrieNode<Payload>>,
    payload: Option<Payload>,
}

impl<P> TrieNode<P> {
    fn new() -> Self {
        Self {
            children: HashMap::new(),
            payload: None,
        }
    }
}

struct TokenTrie<Payload> {
    root: TrieNode<Payload>,
}

impl<Payload> TokenTrie<Payload> {
    fn new() -> Self {
        Self {
            root: TrieNode::new(),
        }
    }

    /// Populated only during `insert` (build phase); frozen thereafter → safe to share across
    /// threads via `&self` reads.
    fn insert(&mut self, tokens: Vec<String>, payload: Payload) {
        if tokens.is_empty() {
            return;
        }
        let mut node = &mut self.root;
        for tk in &tokens {
            node = node
                .children
                .entry(tk.clone())
                .or_insert_with(TrieNode::new);
        }
        node.payload = Some(payload);
    }

    /// Longest matching token-sequence starting at `index`. Returns (span length, &payload).
    fn longest_match(&self, tokens: &[&str], at: usize) -> Option<(usize, &Payload)> {
        let mut node = &self.root;
        let mut best: Option<(usize, &Payload)> = None;
        let mut i = at;
        while i < tokens.len() {
            match node.children.get(tokens[i]) {
                Some(next) => {
                    node = next;
                    i += 1;
                    if let Some(ref p) = node.payload {
                        best = Some((i - at, p));
                    }
                }
                None => break,
            }
        }
        best
    }
}

// ---- Adjacency merge overlay (Swift: `MergedAtom` + `AdjacencyMerger`) ----

/// A possibly-merged atom carrying an optional lexicon payload. (Swift: `MergedAtom<Payload>`.)
#[derive(Debug, Clone)]
pub struct MergedAtom<Payload> {
    pub text: String,
    pub start_offset: usize,
    pub end_offset: usize,
    pub payload: Option<Payload>,
    pub atom_count: usize,
}

/// Builds a token-sequence trie from `(word, payload)` entries (each entry tokenized with the SAME
/// `Tokenizer` so stream/entry tokenization agrees), then merges a live token stream.
/// Greedy longest-match, leftmost tie-break. An automaton hit can never split an atom.
/// (Swift: `AdjacencyMerger<Payload>`.)
pub struct AdjacencyMerger<Payload> {
    trie: TokenTrie<Payload>,
}

impl<Payload: Clone> AdjacencyMerger<Payload> {
    pub fn new<T: Tokenizer + ?Sized>(entries: &[(String, Payload)], tokenizer: &T) -> Self {
        let mut trie = TokenTrie::new();
        for (word, payload) in entries {
            // Insert the entry tokenized with the SAME tokenizer so stream/entry tokenization agrees.
            let toks: Vec<String> = tokenizer.atoms(word).into_iter().map(|t| t.text).collect();
            if !toks.is_empty() {
                trie.insert(toks.clone(), payload.clone());
            }
            // ALSO insert the entry as a single literal token, so a match still succeeds when the
            // stream tokenizes the whole word as one token (robust to tokenizer variance).
            let literal: String = word.chars().filter(|c| !c.is_whitespace()).collect();
            if !literal.is_empty() && toks != vec![literal.clone()] {
                trie.insert(vec![literal], payload.clone());
            }
        }
        Self { trie }
    }

    /// Convenience: build using the default `CharTokenizer`.
    pub fn new_with_char(entries: &[(String, Payload)]) -> Self {
        Self::new(entries, &CharTokenizer)
    }

    pub fn merge(&self, atoms: &[Token]) -> Vec<MergedAtom<Payload>> {
        let texts: Vec<&str> = atoms.iter().map(|a| a.text.as_str()).collect();
        let mut out: Vec<MergedAtom<Payload>> = Vec::new();
        let mut i = 0;
        while i < atoms.len() {
            if let Some((len, payload)) = self.trie.longest_match(&texts, i) {
                let end = i + len;
                let combined: String = atoms[i..end].iter().map(|a| a.text.as_str()).collect();
                out.push(MergedAtom {
                    text: combined,
                    start_offset: atoms[i].start_offset,
                    end_offset: atoms[end - 1].end_offset,
                    payload: Some(payload.clone()),
                    atom_count: len,
                });
                i = end;
            } else {
                let a = &atoms[i];
                out.push(MergedAtom {
                    text: a.text.clone(),
                    start_offset: a.start_offset,
                    end_offset: a.end_offset,
                    payload: None,
                    atom_count: 1,
                });
                i += 1;
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn texts(ts: &[Token]) -> Vec<&str> {
        ts.iter().map(|t| t.text.as_str()).collect()
    }

    #[test]
    fn char_tokenizer_groups_english_and_splits_cjk() {
        let a = CharTokenizer.atoms("然后so，我");
        // CJK char-by-char, English grouped, comma dropped.
        assert_eq!(texts(&a), vec!["然", "后", "so", "我"]);
        assert_eq!(a[0].start_offset, 0);
        assert_eq!(a[0].end_offset, 1);
        // "so" occupies char offsets 2..4
        assert_eq!(a[2].start_offset, 2);
        assert_eq!(a[2].end_offset, 4);
        // comma at char offset 4 dropped → "我" at offset 5
        assert_eq!(a[3].start_offset, 5);
        assert_eq!(a[3].end_offset, 6);
    }

    #[test]
    #[cfg(not(target_arch = "wasm32"))]
    fn jieba_tokenizer_segments_cjk_into_words_with_char_offsets() {
        // jieba emits 然后这个 as whole-word atoms (not char-split); punctuation dropped.
        let a = JiebaTokenizer.atoms("然后这个，东西");
        let words = texts(&a);
        assert!(
            words.contains(&"然后") && words.contains(&"这个") && words.contains(&"东西"),
            "jieba should segment words: {:?}",
            words
        );
        // Offsets are CHAR-based (then=0..2; 这=2 so 这个=2..4; ， at 4 dropped; 东西=5..7).
        let ranhou = a.iter().find(|t| t.text == "然后").unwrap();
        assert_eq!(ranhou.start_offset, 0);
        assert_eq!(ranhou.end_offset, 2);
        let dongxi = a.iter().find(|t| t.text == "东西").unwrap();
        assert_eq!(dongxi.start_offset, 5);
        assert_eq!(dongxi.end_offset, 7);
    }

    #[test]
    #[cfg(not(target_arch = "wasm32"))]
    fn jieba_tokenizer_drops_punctuation_and_whitespace() {
        let a = JiebaTokenizer.atoms("so, basically! 好。");
        for t in &a {
            assert!(
                !t.text
                    .chars()
                    .all(|c| c.is_whitespace() || is_punctuation(c)),
                "no pure-punct/ws tokens: {:?}",
                t
            );
        }
        let words = texts(&a);
        assert!(words.contains(&"so") && words.contains(&"basically"));
    }

    #[test]
    fn adjacency_merger_reassembles_multi_atom_entry() {
        let entries = vec![("然后就是".to_string(), "然后就是".to_string())];
        let m = AdjacencyMerger::new_with_char(&entries);
        let atoms = CharTokenizer.atoms("然后就是我们要做的事情。");
        let merged = m.merge(&atoms);
        let first = &merged[0];
        assert_eq!(first.text, "然后就是");
        assert_eq!(first.atom_count, 4);
        assert_eq!(first.payload.as_deref(), Some("然后就是"));
    }

    #[test]
    fn adjacency_merger_no_false_positive_on_substrings() {
        // "对话"/"对于" must NOT merge into a filler when only "对吧" is registered.
        let entries = vec![("对吧".to_string(), "对吧".to_string())];
        let m = AdjacencyMerger::new_with_char(&entries);
        let atoms = CharTokenizer.atoms("对于这件事");
        let merged = m.merge(&atoms);
        // "对" stays a singleton (no 对吧 match); no payload anywhere.
        assert!(merged.iter().all(|x| x.payload.is_none()));
        assert_eq!(merged[0].text, "对");
        assert_eq!(merged[0].atom_count, 1);
    }
}
