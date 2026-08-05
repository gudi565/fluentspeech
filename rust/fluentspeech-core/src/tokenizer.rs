//! Shared tokenization + adjacency-merge infrastructure.
//!
//! Port of `FluentSpeechCore/Analysis/Tokenizer.swift` (the `TokenAtom` / `Tokenizer` /
//! `AdjacencyMerger` parts). This module HOSTS the shared `Token` / `Tokenizer` trait /
//! `CharTokenizer` / `AdjacencyMerger<Payload>` so that `fillers.rs` and `vague_word.rs` can both
//! `use crate::tokenizer::{...}` without a circular dependency.
//!
//! `CharTokenizer` is the `NLTokenizer(.word)` substitute for the pure-Rust port (no Apple
//! NaturalLanguage crate, no jieba-rs yet). It groups runs of ASCII letters into single Latin
//! tokens and emits each CJK character as its own atom — exactly the atom-of-truth granularity the
//! adjacency-merge trie expects. Whitespace and punctuation are dropped (matching `NLTokenizer(.word)`
//! which emits only word tokens). Offsets are char-based (`Swift` uses `Character` offsets; for BMP
//! Chinese + ASCII text the two agree).
//!
//! Per ARCHITECTURE.md §3.4: tokens are ATOMS and are never split. The trie walks the token stream
//! and merges ADJACENT tokens whose concatenation EXACTLY equals a lexicon entry. Greedy
//! longest-match; leftmost tie-break. An automaton hit can never split an atom.

use std::collections::HashMap;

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

/// Convenience free function mirroring Swift's `Tokenizer.atoms(of:)`, using `CharTokenizer`.
pub fn atoms_of(text: &str) -> Vec<Token> {
    CharTokenizer.atoms(text)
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
