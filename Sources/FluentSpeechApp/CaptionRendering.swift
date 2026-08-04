import SwiftUI
import FluentSpeechCore

// ARCHITECTURE.md §10 — caption rendering. Turns a segment's plain text + its `AnalyzedToken` stream
// into a styled `AttributedString`: filler spans are red + semibold, particles gray, vague words
// underlined, everything else default body. Rendered via `Text(attributedString).textSelection`.
//
// Why the styling lives here (App) and not in FluentSpeechCore: `Color`, `Font`, and
// `AttributedString` are SwiftUI/AppKit types — pulling them into Core would entangle the pure
// logic layer with UI. Core owns the PURE, unit-tested offset→range mapper (`CaptionColoring`); this
// file owns the kind→style mapping that consumes it. macOS 14+.

struct CaptionSegmentView: View {
    let text: String
    let tokens: [AnalyzedToken]

    var body: some View {
        Text(attributed)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var attributed: AttributedString {
        CaptionStyling.attributedText(for: text, tokens: tokens)
    }
}

/// Pure(ish) builder: no global state, fully determined by its inputs. Returns an `AttributedString`
/// (a SwiftUI Foundation type), so it lives in the App target rather than Core. The load-bearing
/// offset→range resolution is delegated to `CaptionColoring` (Core, unit-tested).
enum CaptionStyling {
    static func attributedText(for text: String, tokens: [AnalyzedToken]) -> AttributedString {
        let colored = CaptionColoring.coloredRanges(for: text, tokens: tokens)
        guard !colored.isEmpty else {
            // Fast path: no styling → plain body text, identical to the old `Text(seg.effectiveText)`.
            return AttributedString(text)
        }

        // Build by concatenating plain + styled runs, walking a cursor through `text`. This avoids
        // AttributedString.Index offset math entirely (and its API pitfalls) and works even if a
        // future caller hands in overlapping ranges (degenerate but non-crashing). Colored ranges
        // come from non-overlapping word atoms, so in practice they never overlap.
        let ordered = colored.sorted {
            // Range<String.Index> comparison via offset from the common startIndex.
            lowerOffset($0.range, in: text) < lowerOffset($1.range, in: text)
        }
        var result = AttributedString()
        var cursor = text.startIndex
        for cr in ordered {
            let r = cr.range
            if cursor < r.lowerBound {
                result.append(AttributedString(String(text[cursor..<r.lowerBound])))
            } else if cursor > r.lowerBound {
                // Overlap (shouldn't happen with atom-based tokens): skip this range to avoid
                // double-styling / slicing into an already-consumed region.
                continue
            }
            var run = AttributedString(String(text[r]))
            apply(kind: cr.kind, to: &run)
            result.append(run)
            cursor = r.upperBound
        }
        if cursor < text.endIndex {
            result.append(AttributedString(String(text[cursor..<text.endIndex])))
        }
        return result
    }

    /// TokenKind → visual style. `.word` and `.emotion` keep default body styling (emotion coloring
    /// is intentionally not invented here — no spec for it yet).
    private static func apply(kind: TokenKind, to run: inout AttributedString) {
        switch kind {
        case .filler:
            run.foregroundColor = .red
            run.font = .body.weight(.semibold)
        case .particle:
            run.foregroundColor = .secondary
        case .vague:
            run.underlineStyle = .single
        case .word, .emotion:
            break
        }
    }

    private static func lowerOffset(_ range: Range<String.Index>, in text: String) -> Int {
        text.distance(from: text.startIndex, to: range.lowerBound)
    }
}
