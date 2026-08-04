import Foundation

// MARK: - Audio / Transcript primitives

public struct AudioChunk: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Double
    public let startMs: Int64
    public init(samples: [Float], sampleRate: Double, startMs: Int64) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.startMs = startMs
    }
}

public enum TranscriptEvent: Sendable {
    case partial(text: String, startMs: Int64)   // Apple engine only; never analyzed
    case final(TranscriptSegment)
    case dropped(amountMs: Int)                   // observable backpressure signal
}

public struct TranscriptSegment: Sendable, Identifiable, Hashable {
    public let id: UUID
    public var sessionId: UUID
    public var text: String
    public var startMs: Int64
    public var endMs: Int64
    public var index: Int
    public var editedText: String?       // user edit in the pre-report step
    public var emotionTagsJSON: String?  // lexicon-tagged emotion codes per segment
    public init(
        id: UUID = UUID(),
        sessionId: UUID,
        text: String,
        startMs: Int64,
        endMs: Int64,
        index: Int,
        editedText: String? = nil,
        emotionTagsJSON: String? = nil
    ) {
        self.id = id; self.sessionId = sessionId; self.text = text
        self.startMs = startMs; self.endMs = endMs; self.index = index
        self.editedText = editedText; self.emotionTagsJSON = emotionTagsJSON
    }
    /// Report runs on the edited transcript when present; raw `text` is preserved alongside.
    public var effectiveText: String { editedText ?? text }
}

// MARK: - Tokens

public enum TokenKind: Sendable, Hashable {
    case word, filler, particle, vague, emotion
}

public struct AnalyzedToken: Sendable, Hashable {
    public let text: String
    public let startOffset: Int
    public let endOffset: Int
    public var kind: TokenKind
    public var emotionCode: String?
    public var polarity: Int?
    public var intensity: Int?
    public var fillerWord: String?
    public var vagueSuggestions: [String]?
    public init(
        text: String, startOffset: Int, endOffset: Int, kind: TokenKind,
        emotionCode: String? = nil, polarity: Int? = nil, intensity: Int? = nil,
        fillerWord: String? = nil, vagueSuggestions: [String]? = nil
    ) {
        self.text = text; self.startOffset = startOffset; self.endOffset = endOffset
        self.kind = kind; self.emotionCode = emotionCode; self.polarity = polarity
        self.intensity = intensity; self.fillerWord = fillerWord; self.vagueSuggestions = vagueSuggestions
    }
}

// MARK: - Rules

public enum RuleKind: String, Sendable, CaseIterable, Identifiable {
    case fillerBurst          // 1  LOCAL
    case repetition           // 2  LOCAL
    case missingConclusion    // 3  LLM
    case missingExample       // 4  LLM
    case listenerPerspective  // 5  LLM
    case selfContradiction    // 6  LLM
    case timeAwareness        // 7  LLM
    case goldenLine           // 8  LLM
    case metaphor             // 9  LLM
    case topicDrift           // 10 LLM + LOCAL
    case vagueStance          // 11 LLM (also handles 那个/unclear reference)

    public var id: String { rawValue }
    public var isLocal: Bool { self == .fillerBurst || self == .repetition }
    public var localizedTitle: String {
        switch self {
        case .fillerBurst: "填充词爆发"
        case .repetition: "重复检测"
        case .missingConclusion: "结论缺失"
        case .missingExample: "例子缺失"
        case .listenerPerspective: "听众视角/画面感"
        case .selfContradiction: "前后矛盾"
        case .timeAwareness: "时间感知"
        case .goldenLine: "金句捕捉"
        case .metaphor: "比喻检测"
        case .topicDrift: "主题跑偏"
        case .vagueStance: "立场模糊"
        }
    }
}

public enum Severity: Int, Sendable, Comparable, CaseIterable {
    case low = 0, med = 1, high = 2
    public static func < (l: Severity, r: Severity) -> Bool { l.rawValue < r.rawValue }
}

public struct RuleTrigger: Sendable, Identifiable {
    public let id: UUID
    public var sessionId: UUID
    public var segmentId: UUID?
    public var ruleKind: RuleKind
    public var severity: Severity
    public var message: String
    public var evidence: String
    public var timestampMs: Int64
    public init(
        id: UUID = UUID(), sessionId: UUID, segmentId: UUID? = nil,
        ruleKind: RuleKind, severity: Severity, message: String,
        evidence: String = "", timestampMs: Int64
    ) {
        self.id = id; self.sessionId = sessionId; self.segmentId = segmentId
        self.ruleKind = ruleKind; self.severity = severity; self.message = message
        self.evidence = evidence; self.timestampMs = timestampMs
    }
}

// MARK: - Filler / Word-replacement / Claims

public enum FillerKind: String, Sendable {
    case discourse, dui, english
}

public struct FillerHit: Sendable, Identifiable {
    public let id: UUID
    public var sessionId: UUID
    public var segmentId: UUID
    public var word: String
    public var kind: FillerKind
    public var timestampMs: Int64
    public init(id: UUID = UUID(), sessionId: UUID, segmentId: UUID, word: String, kind: FillerKind, timestampMs: Int64) {
        self.id = id; self.sessionId = sessionId; self.segmentId = segmentId
        self.word = word; self.kind = kind; self.timestampMs = timestampMs
    }
}

public struct WordReplacement: Sendable, Identifiable {
    public let id: UUID
    public var original: String
    public var suggestions: [String]
    public var segmentId: UUID?
    public var timestampMs: Int64
    public init(id: UUID = UUID(), original: String, suggestions: [String], segmentId: UUID? = nil, timestampMs: Int64 = 0) {
        self.id = id; self.original = original; self.suggestions = suggestions
        self.segmentId = segmentId; self.timestampMs = timestampMs
    }
}

public struct SessionClaim: Sendable, Identifiable {
    public let id: UUID
    public var sessionId: UUID
    public var segmentId: UUID
    public var summary: String
    public var createdAt: Int64
    public init(id: UUID = UUID(), sessionId: UUID, segmentId: UUID, summary: String, createdAt: Int64) {
        self.id = id; self.sessionId = sessionId; self.segmentId = segmentId
        self.summary = summary; self.createdAt = createdAt
    }
}

public struct SessionNote: Sendable {
    public var sessionId: UUID
    public var topicEstimate: String?
    public var overallAssessment: String?
    public init(sessionId: UUID, topicEstimate: String? = nil, overallAssessment: String? = nil) {
        self.sessionId = sessionId; self.topicEstimate = topicEstimate; self.overallAssessment = overallAssessment
    }
}

// MARK: - Session summary

public struct SessionSummary: Sendable, Identifiable {
    public let id: UUID
    public var title: String
    public var startedAt: Int64
    public var endedAt: Int64?
    public var engineId: String
    public var modelId: String?
    public init(id: UUID = UUID(), title: String, startedAt: Int64, endedAt: Int64? = nil, engineId: String, modelId: String? = nil) {
        self.id = id; self.title = title; self.startedAt = startedAt; self.endedAt = endedAt
        self.engineId = engineId; self.modelId = modelId
    }
}
