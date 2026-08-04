import Foundation

// ARCHITECTURE.md §10 — caption coloring. The analysis pipeline emits one `AnalyzedToken` per
// word-atom over `segment.effectiveText` (fillers, particles, vague words, plain words). This file
// turns those tokens' Character-grapheme offsets back into `Range<String.Index>` spans the UI can
// style. Kept PURE (Foundation only, no SwiftUI) so the existing FluentSpeechCore test target covers
// it; the `Color`/`AttributedString` styling lives in the app target (see CaptionRendering.swift).
//
// Offset semantics: `Tokenizer.atoms` derives offsets via `text.distance(from: text.startIndex, to:)`,
// i.e. Character (grapheme-cluster) counts from the start. We invert that with
// `text.index(startIndex, offsetBy:)` — the exact inverse, so the round-trip is lossless for the
// same `text`. Drift handling: any token whose span is not FULLY inside `text` is skipped (never
// clamped — clamping would color the wrong substring, which is worse than leaving it plain).

public enum CaptionColoring {
    /// A substring span to style, paired with the token kind that drives its appearance.
    public struct ColoredRange: Sendable, Hashable {
        public let range: Range<String.Index>
        public let kind: TokenKind
        public init(range: Range<String.Index>, kind: TokenKind) {
            self.range = range; self.kind = kind
        }
    }

    /// Map each analyzed token whose `[startOffset, endOffset)` lies fully inside `text` to its
    /// `Range<String.Index>` + kind, in input order. Degenerate (empty) spans and spans that fall
    /// partially or wholly outside `text` (offset drift after an edit, a stale token, etc.) are
    /// skipped rather than clamped.
    ///
    /// - Complexity: O(n·m) where n = `text.count` and m = `tokens.count`. Caption segments are short
    ///   (a sentence or two) with a handful of styled tokens, so the linear-per-token index math is
    ///   negligible; the helper is deliberately simple over a faster single-pass walk.
    public static func coloredRanges(
        for text: String, tokens: [AnalyzedToken]
    ) -> [ColoredRange] {
        var out: [ColoredRange] = []
        out.reserveCapacity(tokens.count)
        let upper = text.count   // O(n) once; bounds checks below are then O(1)
        for tk in tokens {
            // Skip empty/inverted spans — they have no substring to color.
            guard tk.endOffset > tk.startOffset else { continue }
            // Skip anything not fully contained in `text`. NOT clamped: a clamped range would point
            // at the wrong characters and silently mis-color the caption.
            guard tk.startOffset >= 0, tk.endOffset <= upper else { continue }
            let lo = text.index(text.startIndex, offsetBy: tk.startOffset)
            let hi = text.index(text.startIndex, offsetBy: tk.endOffset)
            // Guarded by the bounds check above (startOffset < endOffset <= count), lo < hi holds and
            // both indices are valid; the explicit guard is defensive against any surprising index
            // semantics for unusual grapheme clusters.
            guard lo < hi else { continue }
            out.append(ColoredRange(range: lo..<hi, kind: tk.kind))
        }
        return out
    }
}
