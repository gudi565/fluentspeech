import Foundation

// ARCHITECTURE.md §8.3 — the deep report. LLM-only sections are optional so offline/no-key mode
// can produce a partial report (local sections filled, LLM sections nil). data_stats is ALWAYS
// locally overwritten; LLM numbers are advisory.

public struct ReportHighlight: Codable, Sendable, Equatable {
    public let type: String        // hook | example | authority | contrast | structure | ...
    public let quote: String
    public let reason: String
    public init(type: String, quote: String, reason: String) {
        self.type = type; self.quote = quote; self.reason = reason
    }
}

public struct ReportSentenceRewrite: Codable, Sendable, Equatable {
    public let original: String
    public let rewrite: String
    public let reason: String
    public init(original: String, rewrite: String, reason: String) {
        self.original = original; self.rewrite = rewrite; self.reason = reason
    }
}

public struct ReportWordReplacement: Codable, Sendable, Equatable {
    public let original: String
    public let suggestions: [String]
    public init(original: String, suggestions: [String]) {
        self.original = original; self.suggestions = suggestions
    }
}

public struct ReportFillerPattern: Codable, Sendable, Equatable {
    public let count: Int
    public let per_min: Double
    public let peak_when: String       // e.g. "过渡与举例时"
    public let by_word: [String: Int]
    public init(count: Int, per_min: Double, peak_when: String, by_word: [String: Int]) {
        self.count = count; self.per_min = per_min; self.peak_when = peak_when; self.by_word = by_word
    }
}

public struct ReportBehaviorPatterns: Codable, Sendable, Equatable {
    public let filler: ReportFillerPattern
    public let avoidance: String
    public let hesitation: String
    public let directness_score: Int      // 0–100
    public init(filler: ReportFillerPattern, avoidance: String, hesitation: String, directness_score: Int) {
        self.filler = filler; self.avoidance = avoidance; self.hesitation = hesitation
        self.directness_score = directness_score
    }
}

public struct ReportPersuasionStructure: Codable, Sendable, Equatable {
    public let topic: String
    public let has_hook: Bool
    public let core_point: String
    public let has_argument: Bool
    public let has_cta: Bool
    public let note: String
    public init(topic: String, has_hook: Bool, core_point: String, has_argument: Bool, has_cta: Bool, note: String) {
        self.topic = topic; self.has_hook = has_hook; self.core_point = core_point
        self.has_argument = has_argument; self.has_cta = has_cta; self.note = note
    }
}

public struct ReportDataStats: Codable, Sendable, Equatable {
    public var duration_sec: Double
    public var char_count: Int
    public var word_count: Int
    public var speech_rate_chars_per_min: Double
    public var speech_rate_wpm: Double
    public var filler_count: Int
    public var repetition_count: Int
    public var vague_word_count: Int
    public var expression_density: Double      // content tokens / total tokens
    public init(duration_sec: Double, char_count: Int, word_count: Int,
                speech_rate_chars_per_min: Double, speech_rate_wpm: Double,
                filler_count: Int, repetition_count: Int, vague_word_count: Int, expression_density: Double) {
        self.duration_sec = duration_sec; self.char_count = char_count; self.word_count = word_count
        self.speech_rate_chars_per_min = speech_rate_chars_per_min; self.speech_rate_wpm = speech_rate_wpm
        self.filler_count = filler_count; self.repetition_count = repetition_count
        self.vague_word_count = vague_word_count; self.expression_density = expression_density
    }
}

public struct ReportEmotionalTone: Codable, Sendable, Equatable {
    public let dominant_categories: [String]
    public let polarity_balance: String
    public let evidence: String
    public init(dominant_categories: [String], polarity_balance: String, evidence: String) {
        self.dominant_categories = dominant_categories; self.polarity_balance = polarity_balance; self.evidence = evidence
    }
}

public struct ReportScoring: Codable, Sendable, Equatable {
    public let clarity: Double
    public let precision: Double
    public let structure: Double
    public let engagement: Double
    public let pace: Double
    public init(clarity: Double, precision: Double, structure: Double, engagement: Double, pace: Double) {
        self.clarity = clarity; self.precision = precision; self.structure = structure
        self.engagement = engagement; self.pace = pace
    }
}

public struct ReportNextPractice: Codable, Sendable, Equatable {
    public let core_direction: String
    public let actions: [String]
    public init(core_direction: String, actions: [String]) {
        self.core_direction = core_direction; self.actions = actions
    }
}

public struct Report: Codable, Sendable {
    public var total_score: Int                 // 0–100
    public var positioning: String              // 一句定位
    public var highlights: [ReportHighlight]
    public var per_sentence_rewrites: [ReportSentenceRewrite]
    public var word_replacements: [ReportWordReplacement]
    public var behavior_patterns: ReportBehaviorPatterns?
    public var persuasion_structure: ReportPersuasionStructure?
    public var data_stats: ReportDataStats
    public var emotional_tone: ReportEmotionalTone?
    public var scoring: ReportScoring
    public var next_practice_focus: ReportNextPractice?
    // provenance / comparability (ARCHITECTURE.md §12 risk #9)
    public var model_id: String?
    public var schema_version: String
    public var generated_at_ms: Int64
    public var offline: Bool

    public init(
        total_score: Int, positioning: String, highlights: [ReportHighlight],
        per_sentence_rewrites: [ReportSentenceRewrite], word_replacements: [ReportWordReplacement],
        behavior_patterns: ReportBehaviorPatterns?, persuasion_structure: ReportPersuasionStructure?,
        data_stats: ReportDataStats, emotional_tone: ReportEmotionalTone?, scoring: ReportScoring,
        next_practice_focus: ReportNextPractice?, model_id: String?, schema_version: String,
        generated_at_ms: Int64, offline: Bool
    ) {
        self.total_score = total_score; self.positioning = positioning; self.highlights = highlights
        self.per_sentence_rewrites = per_sentence_rewrites; self.word_replacements = word_replacements
        self.behavior_patterns = behavior_patterns; self.persuasion_structure = persuasion_structure
        self.data_stats = data_stats; self.emotional_tone = emotional_tone; self.scoring = scoring
        self.next_practice_focus = next_practice_focus; self.model_id = model_id
        self.schema_version = schema_version; self.generated_at_ms = generated_at_ms; self.offline = offline
    }
}

public enum ReportSchemaVersion {
    public static let current = "1.0.0"
}
