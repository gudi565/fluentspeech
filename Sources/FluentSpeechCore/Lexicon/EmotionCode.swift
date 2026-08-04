import Foundation

// ARCHITECTURE.md §3.2 — 7 top-level emotion categories (乐/好/怒/哀/惧/恶/惊). The DLUT ontology
// refines these into 21 subcategory codes (PA/PE/.../NL/PC); we store the raw code string and
// resolve the top-level category for coloring/reporting. Polarity 0/1/2/3; intensity 1/3/5/7/9.

public enum EmotionCategory: String, Sendable, CaseIterable {
    case joy = "乐"
    case like = "好"
    case anger = "怒"
    case sorrow = "哀"
    case fear = "惧"
    case disgust = "恶"
    case surprise = "惊"

    public var localizedTitle: String { rawValue }
}

public enum EmotionCode {
    /// Resolve a DLUT subcategory code (e.g. "PA", "NB") to its top-level category.
    /// Mapping follows the 大连理工情感词汇本体 published taxonomy.
    public static func category(forCode code: String) -> EmotionCategory? {
        switch code {
        case "PA", "PE", "PD", "PH", "PG", "PB", "PK": return .joy
        case "PF": return .like
        case "NA": return .anger
        case "NB", "PC": return .sorrow
        case "NI", "NC", "NG", "NE", "ND", "NN", "NK", "NL": return .fear
        case "NH", "NJ": return .disgust
        default: return nil
        }
    }
}
