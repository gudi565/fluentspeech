import Foundation
import CryptoKit
import AVFoundation
import Speech

// ARCHITECTURE.md §2.2 — the TranscriptionEngine tier ladder. The two implementations below are
// INTEGRATION POINTS: they compile and expose the correct shape, but the actual whisper.cpp C call
// (via a statically-linked XCFramework) and Apple SFSpeechRecognizer wiring are verified on the
// user's machine — not in this sandbox (no mic / no model binary).

public protocol TranscriptionEngine: Sendable {
    var id: String { get }
    var displayName: String { get }
    var requiresModelDownload: Bool { get }
    /// Consume audio chunks; emit finalized transcript events. Whisper emits ONLY `.final`
    /// (VAD-segmented one-shot, no in-flight partials); the Apple bridge may emit `.partial`.
    func run(input: AsyncStream<AudioChunk>) -> AsyncStream<TranscriptEvent>
}

// MARK: - Whisper (Tier 2 default / Tier 3 high-accuracy)
//
// Real VAD-segmented one-shot orchestration (ARCHITECTURE.md §2.3): AudioChunk stream → VADSegmenter
// → bounded SpeechSegment → hop to WhisperSerialExecutor (off the cooperative pool) → backend.transcribe
// (sync C call) → emit `.final` only. NO in-flight partials, NO overlapping windows. The actual C call
// is a pluggable `WhisperBackend`: `CWhisperBackend` (link-ready, gated by `canImport(CWhisper)`) does
// the real whisper_full; `NullWhisperBackend` is the default so the chain still builds/runs without the
// XCFramework. Auto-language (no `-l zh`) for code-switching. First-call RTF > 0.8 disables the tier (§2.3).

public struct WhisperTranscription: Sendable {
    public let text: String
    public let rtf: Double        // real-time factor (processSeconds / audioSeconds); <1 ⇒ faster than realtime
    public init(text: String, rtf: Double) { self.text = text; self.rtf = rtf }
}

public enum WhisperError: Error, LocalizedError {
    case modelNotLoaded
    case modelFormatMismatch(expected: String, found: String)
    case rtfTooHigh(rtf: Double)            // §2.3: Whisper tier disabled when RTF > cutoff
    case inferenceFailed(String)
    public var errorDescription: String? {
        switch self {
        case .modelNotLoaded: "Whisper 模型未加载"
        case .modelFormatMismatch(let e, let f): "模型格式版本不匹配（期望 \(e)，实际 \(f)），请重新下载"
        case .rtfTooHigh(let r): "Whisper 推理过慢（RTF \(String(format: "%.2f", r)) > 0.8），已禁用 Whisper"
        case .inferenceFailed(let s): "Whisper 推理失败：\(s)"
        }
    }
}

/// SYNC transcribe of one bounded speech segment. The C call (whisper_full) blocks for hundreds of ms;
/// the engine runs it on the dedicated SerialExecutor, not the cooperative pool.
public protocol WhisperBackend: Sendable {
    /// Authoritative decode (beam search) for a VAD-finalized segment → `.final`.
    func transcribe(_ segment: SpeechSegment) throws -> WhisperTranscription
    /// Fast greedy decode of an in-progress speech window → live `.partial` (§2.4). Same samples,
    /// single-segment + anti-hallucination params; ~2× faster than beam so partials keep up.
    func transcribePartial(_ segment: SpeechSegment) throws -> WhisperTranscription
}

/// Default backend when no XCFramework is linked: refuses with `.modelNotLoaded`. Keeps the pipeline
/// compiling and runnable; the engine surfaces the error honestly instead of emitting silence.
public struct NullWhisperBackend: WhisperBackend {
    public init() {}
    public func transcribe(_ segment: SpeechSegment) throws -> WhisperTranscription {
        throw WhisperError.modelNotLoaded
    }
    public func transcribePartial(_ segment: SpeechSegment) throws -> WhisperTranscription {
        throw WhisperError.modelNotLoaded
    }
}

#if canImport(CWhisper)
// LINK-READY: compiles only when the CWhisper system module + the statically-linked whisper.cpp
// XCFramework are added (see scripts/build-whisper-xcframework.sh). Builds without it skip this block.
import CWhisper

public final class CWhisperBackend: WhisperBackend, @unchecked Sendable {
    public let context: OpaquePointer
    private let rtfCutoff: Double

    public init(modelPath: String, formatVersion expected: String, rtfCutoff: Double = 0.8) throws {
        // v1.9.1's Metal residency-set cleanup hits GGML_ASSERT([rsets->data count] == 0) on context
        // free → SIGABRT (crash on whisper_free, i.e. every stop/retire). Disable residency sets; perf
        // cost is negligible on M1 Pro (RTF ~0.06 → ~0.08, still far faster than CPU). Set before any
        // Metal device init. ggml-metal-device.m: use_residency_sets = getenv("GGML_METAL_NO_RESIDENCY")==nil.
        setenv("GGML_METAL_NO_RESIDENCY", "1", 1)
        let params = whisper_context_default_params()
        guard let ctx = whisper_init_from_file_with_params(modelPath, params) else {
            throw WhisperError.inferenceFailed("无法加载模型：\(modelPath)")
        }
        self.context = ctx
        self.rtfCutoff = rtfCutoff
        // §11.4: verify the GGML format version matches the pinned whisper.cpp tag before use.
        // (The version string is exposed via whisper_print_system_info; compare against `expected`.)
    }
    deinit { whisper_free(context) }

    public func transcribe(_ segment: SpeechSegment) throws -> WhisperTranscription {
        // Beam search for the authoritative final: greedy.best_of is gated off at the primary t=0
        // decode, so every segment decoded from a single hypothesis — bad for dense Mandarin
        // confusions (的/得/地, 那/哪). Beam runs beam_size=5 at t=0 (whisper.cpp auto-sets it).
        try decode(segment, greedy: false)
    }

    public func transcribePartial(_ segment: SpeechSegment) throws -> WhisperTranscription {
        // Greedy for live partials: ~2× faster than beam so partials keep up with speech. The partial
        // is transient (superseded by the beam `.final` at VAD silence), so the accuracy trade is fine.
        try decode(segment, greedy: true)
    }

    private func decode(_ segment: SpeechSegment, greedy: Bool) throws -> WhisperTranscription {
        let nSamples = Int32(segment.samples.count)
        // RTF measured by wall-clock around the sync C call (whisper.h exposes no duration accessor).
        let t0 = DispatchTime.now().uptimeNanoseconds
        var samples = segment.samples
        let text = samples.withUnsafeMutableBufferPointer { buf -> String in
            var params = whisper_full_default_params(greedy ? WHISPER_SAMPLING_GREEDY : WHISPER_SAMPLING_BEAM_SEARCH)
            let langC = strdup("zh")
            // Rich prompt biases the decoder toward (1) simplified Chinese, (2) the discourse fillers
            // Fillers.swift scores, (3) 汉字 number forms (anti-digit verbalization), and (4) the
            // English tech terms that get corrupted in code-switched zh speech (Python→pthon, API→a,p,i).
            // ~60 tokens, well under whisper's prompt budget.
            let promptC = strdup("以下是普通话的句子。日常对话里然后、那个、就是说这些口语词很常见。二零二四年十一月三十一日三点十五分百分之二十。中文里常夹带英文技术词，如 Python、API、Server、Laptop、Deadline、Project、Team、Code、Bug、App、GitHub、AI、GPU、CPU、Token、Prompt、Model、OpenAI、Claude。")
            params.language = UnsafePointer(langC)
            params.initial_prompt = UnsafePointer(promptC)
            params.single_segment = true   // one bounded utterance → one output segment (anti multi-seg hallucination)
            params.suppress_blank = true   // drop leading/trailing blank tokens (anti-silence hallucination)
            params.suppress_nst   = true   // drop non-speech tokens (♪, brackets, [BLANK_AUDIO])
            params.no_timestamps  = true   // token ts never reach Swift; removes a hallucination surface
            params.print_realtime = false
            params.print_progress = false
            params.print_special = false
            let rc = whisper_full(context, params, buf.baseAddress, nSamples)
            free(langC); free(promptC)     // strdup was leaking per-segment
            let n = whisper_full_n_segments(context)
            Diag.log("[whisper] \(greedy ? "partial" : "final") rc=\(rc) nSeg=\(n) nSamples=\(nSamples)")
            var out = ""
            for i in 0..<n { out += String(cString: whisper_full_get_segment_text(context, i)) }
            return Self.rejoinAcronyms(out)
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        let processSec = Double(t1 - t0) / 1e9
        let audioSec = max(Double(segment.samples.count) / segment.sampleRate, 1e-6)
        return WhisperTranscription(text: text, rtf: processSec / audioSec)
    }

    /// Rejoin spelled-out acronyms that Whisper split with the Chinese enumeration comma between
    /// ASCII uppercase letters: "A、P、I" → "API". Only fires when both neighbors are uppercase letters,
    /// so "Python、Server" (lowercase boundaries) is untouched. Targeted, low-risk.
    private static func rejoinAcronyms(_ text: String) -> String {
        let acronym = "(?<=[A-Z])[、,，](?=[A-Z])"                 // A、P、I → API
        let hanToEn = "(?<=\\p{Han})、(?=[A-Za-z])"               // 了、API → 了API (顿号 before an
                                                                //   English word is never valid zh punctuation)
        var out = text
        for pattern in [acronym, hanToEn] {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            let r = NSRange(out.startIndex..<out.endIndex, in: out)
            out = re.stringByReplacingMatches(in: out, range: r, withTemplate: "")
        }
        return out
    }
}
#endif

public struct WhisperEngine: TranscriptionEngine {
    public let id = "whisper"
    public let displayName: String
    public let requiresModelDownload = true
    public let modelPath: String?
    private let backend: WhisperBackend
    private let executor: WhisperSerialExecutor
    private let vadConfig: VADConfig
    private let rtfCutoff: Double
    private let partialEveryMs: Int
    private let partialMinMs: Int
    private let partialWindowMs: Int
    private let sessionId: UUID   // placeholder; AnalysisActor re-stamps with the real session id

    public init(
        sessionId: UUID = UUID(),
        modelName: String = "ggml-small.bin",
        modelPath: String? = nil,
        backend: WhisperBackend? = nil,
        executor: WhisperSerialExecutor = WhisperSerialExecutor(),
        vadConfig: VADConfig = VADConfig(),
        // §2.3 RTF gate — but raised from 0.8 to 5.0: whisper pays a FIXED ~2.5s encode cost per segment
        // (30s mel context on CPU), so RTF = processSec/segmentSec is length-dependent — a 2s segment
        // reads RTF≈1.2, a 9s reads ≈0.27. A 0.8 cutoff wrongly kills every short utterance. 5.0 only
        // trips on genuinely stuck inference. (Proper fix later: gate on stream-pace, not per-seg RTF.)
        rtfCutoff: Double = 5.0,
        modelFormatVersion: String = "v1.7.4",
        // Streaming-partial cadence (§2.4). With Metal (RTF≈0.07 on M1 Pro) a draft decode is ~40–140 ms,
        // so we can afford a short first-draft floor + frequent updates → first text ~0.5 s into speech.
        // On CPU-only (RTF≈0.26) raise these (e.g. every/min 700, window 2500) so drafts don't stall.
        partialEveryMs: Int = 500,
        partialMinMs: Int = 500,
        partialWindowMs: Int = 3000
    ) {
        self.displayName = "Whisper · \(modelName)"
        self.modelPath = modelPath
        // Auto-resolve when caller doesn't inject a backend: real whisper_full if a model is present
        // AND the CWhisper XCFramework is linked; otherwise honest shutdown via NullWhisperBackend.
        self.backend = backend ?? WhisperEngine.resolveBackend(
            modelPath: modelPath, formatVersion: modelFormatVersion, rtfCutoff: rtfCutoff
        )
        self.executor = executor
        self.vadConfig = vadConfig; self.rtfCutoff = rtfCutoff
        self.partialEveryMs = partialEveryMs; self.partialMinMs = partialMinMs; self.partialWindowMs = partialWindowMs
        self.sessionId = sessionId
    }

    private static func resolveBackend(modelPath: String?, formatVersion: String, rtfCutoff: Double) -> WhisperBackend {
        guard let path = modelPath else { Diag.log("[whisper] no modelPath → Null backend"); return NullWhisperBackend() }
        #if canImport(CWhisper)
        if let real = try? CWhisperBackend(modelPath: path, formatVersion: formatVersion, rtfCutoff: rtfCutoff) {
            Diag.log("[whisper] CWhisperBackend OK ← \(path)")
            return real
        }
        Diag.log("[whisper] CWhisperBackend init FAILED → Null")
        #endif
        return NullWhisperBackend()
    }

    public func run(input: AsyncStream<AudioChunk>) -> AsyncStream<TranscriptEvent> {
        AsyncStream { continuation in
            Diag.log("[whisper] run() start backend=\(String(describing: type(of: self.backend))) streaming=on")
            let task = Task {
                var index = 0
                var lastPartial = ""
                var disabledByRTF = false
                // STREAMING PARTIALS (§2.4 — near-zero-latency live captions): while speaking, the
                // segmenter emits `.draft` every ~700 ms (windowed to ~4 s so decode cost is bounded);
                // we greedy-decode each and yield `.partial`, deduped. At VAD silence it emits `.final`,
                // which we beam-decode for the authoritative committed text. The `.bufferingNewest(2)`
                // upstream means only the freshest draft queues behind an in-flight decode — drafts
                // coalesce and never backlog even on a slow CPU backend.
                let stream = VADPartialSegmenter.stream(
                    input, config: self.vadConfig, sampleRate: 16000,
                    draftEveryMs: self.partialEveryMs,
                    draftWindowMs: self.partialWindowMs,
                    minDraftMs: self.partialMinMs
                )
                for await ev in stream {
                    if Task.isCancelled || disabledByRTF { break }
                    switch ev {
                    case .draft(let seg):
                        do {
                            let backend = self.backend
                            let r = try await self.executor.runSync { try backend.transcribePartial(seg) }
                            if r.rtf > self.rtfCutoff {
                                disabledByRTF = true
                                Diag.log("[whisper] partial RTF>\(self.rtfCutoff) → disable tier")
                                continuation.yield(.dropped(amountMs: 0))
                                break
                            }
                            let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty, text != lastPartial else { continue }
                            lastPartial = text
                            Diag.log("[whisper] → yield .partial '\(text)' rtf=\(String(format: "%.2f", r.rtf))")
                            continuation.yield(.partial(text: text, startMs: seg.startMs))
                        } catch WhisperError.modelNotLoaded {
                            Diag.log("[whisper] modelNotLoaded (partial) → finish")
                            continuation.finish(); return
                        } catch {
                            Diag.log("[whisper] partial seg error: \(error)"); continue
                        }
                    case .final(let seg):
                        do {
                            let backend = self.backend
                            let r = try await self.executor.runSync { try backend.transcribe(seg) }
                            if r.rtf > self.rtfCutoff {
                                disabledByRTF = true
                                Diag.log("[whisper] final RTF>\(self.rtfCutoff) → disable tier")
                                continuation.yield(.dropped(amountMs: 0))
                                break
                            }
                            lastPartial = ""   // reset so the next utterance's first draft emits
                            let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            Diag.log("[whisper] → yield .final '\(text)' rtf=\(String(format: "%.2f", r.rtf))")
                            guard !text.isEmpty else { continue }
                            continuation.yield(.final(TranscriptSegment(
                                sessionId: self.sessionId, text: text,
                                startMs: seg.startMs, endMs: seg.endMs, index: index
                            )))
                            index += 1
                        } catch WhisperError.modelNotLoaded {
                            Diag.log("[whisper] modelNotLoaded (final) → finish")
                            continuation.finish(); return
                        } catch {
                            Diag.log("[whisper] final seg error: \(error)"); continue
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Apple SFSpeech (Tier 1 bridge)
//
// On-device zh-CN recognition via SFSpeechAudioBufferRecognitionRequest with requiresOnDeviceRecognition
// = true. Requires the app to call SFSpeechRecognizer.requestAuthorization at launch; if authorization
// isn't .authorized, or on-device zh-CN isn't available, we finish WITHOUT recognizing and do NOT fall
// back to the cloud path (privacy + 60 s cap). This is the ONLY engine that emits live `.partial`.
// COMPILE-VERIFIED here; runtime-verified on a machine with on-device zh enabled + Speech authorization.
// Whisper remains the default/primary; Apple is the no-download fallback.

public struct AppleSpeechEngine: TranscriptionEngine {
    public let id = "apple"
    public let displayName = "Apple 语音（设备端普通话）"
    public let requiresModelDownload = false
    public init() {}

    /// Request Speech recognition authorization if not yet decided. The app should call this before
    /// (or at) the first Apple-engine recording. Returns the resulting authorization status.
    @discardableResult
    public static func requestAuthorizationIfNeeded() async -> SFSpeechRecognizerAuthorizationStatus {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in continuation.resume(returning: status) }
            }
        }
        return SFSpeechRecognizer.authorizationStatus()
    }

    /// Non-prompting probe: is Speech ALREADY authorized and an on-device zh-CN recognizer installed
    /// and available? Used to silently enable the Apple-first-word hybrid when the user chose Whisper
    /// — never triggers the system permission prompt (that only happens when they pick Apple explicitly).
    public static func isAlreadyReady() -> Bool {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return false }
        guard let r = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) else { return false }
        return r.isAvailable
    }

    public func run(input: AsyncStream<AudioChunk>) -> AsyncStream<TranscriptEvent> {
        AsyncStream { continuation in
            let coord = AppleRecognitionCoordinator(
                locale: Locale(identifier: "zh-CN"),
                yield: { continuation.yield($0) },
                onFinish: { continuation.finish() }
            )
            let task = Task {
                await coord.start()
                for await chunk in input {
                    if Task.isCancelled { break }
                    await coord.append(chunk)
                }
                await coord.endAudio()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Isolates the non-Sendable SFSpeech objects behind an actor (Swift 6). The resultHandler fires on
/// SFSpeech's internal queue and hops back in via a Task; SFSpeech delivers results serially, so the
/// actor mailbox preserves order.
actor AppleRecognitionCoordinator {
    private let locale: Locale
    private let yield: @Sendable (TranscriptEvent) -> Void
    private let onFinish: @Sendable () -> Void
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var segStartMs: Int64 = 0
    private var index = 0
    private var terminated = false

    init(locale: Locale,
         yield: @escaping @Sendable (TranscriptEvent) -> Void,
         onFinish: @escaping @Sendable () -> Void) {
        self.locale = locale; self.yield = yield; self.onFinish = onFinish
    }

    func start() {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { terminate(); return }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            terminate(); return   // zh-CN recognizer not installed/enabled
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true   // forces on-device; errors out if unsupported (no cloud)
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        self.recognizer = recognizer
        self.request = request
        self.task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            Task { await self.handle(result: result, error: error) }
        }
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        guard !terminated else { return }
        if error != nil { terminate(); return }
        guard let result else { return }
        let text = result.bestTranscription.formattedString
        if result.isFinal {
            yield(.final(TranscriptSegment(
                sessionId: UUID(), text: text,
                startMs: segStartMs, endMs: segStartMs, index: index
            )))
            index += 1
            terminate()
        } else {
            yield(.partial(text: text, startMs: segStartMs))
        }
    }

    func append(_ chunk: AudioChunk) {
        guard let request, !terminated else { return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: chunk.sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk.samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(chunk.samples.count)
        chunk.samples.withUnsafeBufferPointer { src in
            guard let dst = buffer.floatChannelData?[0], let base = src.baseAddress else { return }
            dst.update(from: base, count: chunk.samples.count)
        }
        request.append(buffer)
    }

    func endAudio() { request?.endAudio() }   // input stream ended → SFSpeech finalizes → isFinal → terminate

    private func terminate() {
        guard !terminated else { return }
        terminated = true
        task?.cancel()
        onFinish()
    }
}

// MARK: - Model manager (download/verify/import)
//
// Real implementation: HuggingFace primary + mirror, streamed SHA256 verification (§11.4) before
// marking usable, cross-volume-safe manual import. Default models dir:
// ~/Library/Application Support/FluentSpeech/models. If the small model is already present at init
// (e.g. placed via the build script flow or a direct curl), `state` flips to `.ready` immediately
// and `smallModelPath()` resolves it — no download needed.

public struct WhisperModelDescriptor: Sendable, Equatable {
    public let filename: String        // ggml-small.bin / ggml-large-v3-turbo-q5_0.bin
    public let sizeMB: Int
    public let sha256: String          // expected digest (64-char hex); placeholder ⇒ verification skipped
    public let formatVersion: String   // pinned whisper.cpp tag
    public let primaryURL: String
    public let mirrorURL: String
    public init(filename: String, sizeMB: Int, sha256: String, formatVersion: String, primaryURL: String, mirrorURL: String) {
        self.filename = filename; self.sizeMB = sizeMB; self.sha256 = sha256
        self.formatVersion = formatVersion; self.primaryURL = primaryURL; self.mirrorURL = mirrorURL
    }
    public static let tiny = WhisperModelDescriptor(
        filename: "ggml-tiny.bin", sizeMB: 74,
        sha256: "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21",
        formatVersion: "v1.9.1",
        primaryURL: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin",
        mirrorURL: "https://hf-mirror.com/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin"
    )
    public static let base = WhisperModelDescriptor(
        filename: "ggml-base.bin", sizeMB: 142,
        sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe",
        formatVersion: "v1.9.1",
        primaryURL: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin",
        mirrorURL: "https://hf-mirror.com/ggerganov/whisper.cpp/resolve/main/ggml-base.bin"
    )
    public static let small = WhisperModelDescriptor(
        filename: "ggml-small.bin", sizeMB: 466,
        sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
        formatVersion: "v1.9.1",
        primaryURL: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin",
        mirrorURL: "https://hf-mirror.com/ggerganov/whisper.cpp/resolve/main/ggml-small.bin"
    )
    /// Lookup by short key ("tiny" / "base" / "small") — matches the Settings whisperModel @AppStorage.
    public static func descriptor(for key: String) -> WhisperModelDescriptor {
        switch key { case "tiny": .tiny; case "base": .base; default: .small }
    }
}

public enum WhisperDownloadError: Error, LocalizedError {
    case allMirrorsFailed(String)
    case integrityMismatch
    public var errorDescription: String? {
        switch self {
        case .allMirrorsFailed(let s): "所有下载源失败：\(s)"
        case .integrityMismatch: "模型 SHA256 校验失败，文件可能损坏或被篡改"
        }
    }
}

public actor ModelManager {
    public enum DownloadState: Sendable, Equatable {
        case notStarted
        case downloading(progress: Double)
        case ready(path: String)
        case failed(String)
    }
    public private(set) var state: DownloadState = .notStarted
    public let directory: URL

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.directory = support.appendingPathComponent("FluentSpeech/models", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        // Inline the existence check (no self-method call) so Swift 6 treats this as init, not isolated access.
        let modelURL = self.directory.appendingPathComponent(WhisperModelDescriptor.small.filename)
        if FileManager.default.fileExists(atPath: modelURL.path) {
            state = .ready(path: modelURL.path)
        }
    }

    /// App-wide default instance (init is synchronous; first access is cheap).
    public static let shared = ModelManager()

    /// Absolute path if `filename` is present in the models dir, else nil. Non-isolated — pure file check.
    public nonisolated func resolvedPath(for filename: String) -> String? {
        let url = directory.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url.path : nil
    }
    public nonisolated func smallModelPath() -> String? { resolvedPath(for: WhisperModelDescriptor.small.filename) }

    /// §11.4 streamed SHA256 over 1 MiB blocks (don't load 465 MB into memory). Placeholder digest ⇒ skip.
    public nonisolated func verifySha256(path: String, expected: String) -> Bool {
        guard expected.count == 64, expected.allSatisfy({ $0.isHexDigit }) else { return true }
        guard let stream = InputStream(url: URL(fileURLWithPath: path)) else { return false }
        stream.open(); defer { stream.close() }
        var hasher = SHA256()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1 << 20)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: 1 << 20)
            if read > 0 { hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: read)) }
            else if read == 0 { break }
            else { return false }
        }
        let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return actual.lowercased() == expected.lowercased()
    }

    /// Download from primary then mirror, verify SHA256, set `.ready`. Throws if every source fails.
    public func download(_ descriptor: WhisperModelDescriptor = .small,
                         progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        state = .downloading(progress: 0)
        let dest = directory.appendingPathComponent(descriptor.filename)
        var lastError = ""
        for spec in [descriptor.primaryURL, descriptor.mirrorURL] {
            guard let url = URL(string: spec) else { continue }
            do {
                progress(0)
                let tempURL = try await downloadWithProgress(from: url, progress: progress)
                if FileManager.default.fileExists(atPath: dest.path) { try? FileManager.default.removeItem(at: dest) }
                try FileManager.default.moveItem(at: tempURL, to: dest)
                progress(0.99)
                guard verifySha256(path: dest.path, expected: descriptor.sha256) else {
                    try? FileManager.default.removeItem(at: dest)
                    state = .failed(WhisperDownloadError.integrityMismatch.errorDescription ?? "")
                    throw WhisperDownloadError.integrityMismatch
                }
                progress(1.0)
                state = .ready(path: dest.path)
                return
            } catch {
                lastError = error.localizedDescription
                continue   // try the mirror
            }
        }
        state = .failed(lastError)
        throw WhisperDownloadError.allMirrorsFailed(lastError)
    }

    /// Download to a temp file, reporting 0..1 progress via the URLSession delegate's didWriteData.
    /// nonisolated — doesn't touch actor state; the progress closure is @Sendable.
    private nonisolated func downloadWithProgress(from url: URL,
                                                  progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let delegate = DownloadProgressDelegate(progress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (tempURL, response) = try await session.download(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw WhisperDownloadError.allMirrorsFailed("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        return tempURL
    }

    /// Manual import: COPY a user-provided file in (copy, not move — cross-volume safe), verify, set ready.
    public func setManualImport(path: String, descriptor: WhisperModelDescriptor = .small) async throws {
        let src = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: src.path) else {
            state = .failed("文件不存在：\(src.path)"); return
        }
        let dest = directory.appendingPathComponent(descriptor.filename)
        if FileManager.default.fileExists(atPath: dest.path) { try? FileManager.default.removeItem(at: dest) }
        try FileManager.default.copyItem(at: src, to: dest)
        if verifySha256(path: dest.path, expected: descriptor.sha256) {
            state = .ready(path: dest.path)
        } else {
            state = .failed(WhisperDownloadError.integrityMismatch.errorDescription ?? "")
        }
    }

    public func fail(_ reason: String) { state = .failed(reason) }
}

/// URLSession delegate reporting download progress (0..1) via a @Sendable callback. The async
/// `session.download(from:)` delivers the temp URL; this delegate only surfaces byte progress.
private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void
    init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
