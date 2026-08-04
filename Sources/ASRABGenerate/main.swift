import Foundation
import FluentSpeechCore

// ASRABGenerate — run the REAL whisper engine as the ASR under test for the A/B gate.
//
// For each embedded clip spec: synthesize the known reference via `say` → 16k mono WAV → transcribe
// with CWhisperBackend (the real whisper_full). Then build a manifest (references) + predictions
// (whisper transcripts) and score filler recall/precision per accent via ASRABScorer — the #1
// pre-launch gate exercised against a real engine, not canned data.
//
// CAVEAT: `say` produces clean TTS, not messy human speech — so these numbers are an optimistic
// upper bound and a pipeline-integration check, NOT real-world ASR performance. Real recall/precision
// needs ~25-35 recorded human clips (ARCHITECTURE §验证). TTS still validates: whisper transcript
// format ↔ scorer expectations, filler matching on real ASR output, and per-accent aggregation.
//
// Usage: swift run ASRABGenerate   (model auto-resolved)

@main
struct ASRABGenerate {
    static func main() async {
        let modelPath = ModelManager.shared.smallModelPath() ?? ""
        guard FileManager.default.fileExists(atPath: modelPath) else {
            stderr("✗ 模型未就绪：~/Library/Application Support/FluentSpeech/models/ggml-small.bin")
            exit(EX_DATAERR)
        }

        // (id, accent, voice, reference). accent groups aggregation; text is simplified (whisper forced zh+简体).
        let specs: [(id: String, accent: String, voice: String, reference: String)] = [
            ("s1", "standard",   "Tingting", "今天天气很好，我们去公园散步吧。"),
            ("s2", "standard",   "Tingting", "那个，我觉得，就是这个方案，其实还可以再优化，然后我们再决定。"),
            ("s3", "standard",   "Tingting", "大家好，欢迎参加今天的会议，请各位准时到场。"),
            ("t1", "taiwanese",  "Meijia",   "我觉得这件事挺不错的，我们可以试试看。"),
            ("t2", "taiwanese",  "Meijia",   "那个，我想请问一下，就是这个问题怎么解决。"),
            ("c1", "code-switch","Tingting", "我们用 Python 写了一个 API，把数据传到 server。"),
            ("c2", "code-switch","Tingting", "那个，就是记得带 laptop 来开会。"),
            ("c3", "code-switch","Tingting", "OK 那个我觉得，这个 deadline 有点紧，就是能不能延期。"),
        ]

        guard let backend = try? CWhisperBackend(modelPath: modelPath, formatVersion: "v1.7.4") else {
            stderr("✗ 模型加载失败"); exit(EX_SOFTWARE)
        }

        let workdir = NSTemporaryDirectory() + "fluentspeech_ab"
        try? FileManager.default.createDirectory(atPath: workdir, withIntermediateDirectories: true)

        var clips: [ABClip] = []
        var preds: [ABPrediction] = []
        print("=== 真 whisper 转写每个 clip ===")
        for spec in specs {
            let wav = "\(workdir)/\(spec.id).wav"
            try? synth(spec.reference, voice: spec.voice, fallback: "Tingting", wav: wav)
            guard let (samples, sr) = readWav16(wav) else {
                stderr("  ✗ 解析 wav 失败: \(spec.id)"); continue
            }
            let secs = Double(samples.count) / sr
            let seg = SpeechSegment(samples: samples, sampleRate: sr, startMs: 0, endMs: Int64(secs * 1000))
            let text = ((try? backend.transcribe(seg))?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            print("[\(spec.accent)] \(spec.id)")
            print("  ref: \(spec.reference)")
            print("  asr: \(text)")
            clips.append(ABClip(id: spec.id, file: "\(spec.id).wav", accent: spec.accent,
                                reference: spec.reference, referenceFillers: []))
            preds.append(ABPrediction(clipId: spec.id, transcript: text, vadFalseNegativeSegments: 0))
        }

        let dataset = ABDataset(clips: clips)
        let predMap = Dictionary(uniqueKeysWithValues: preds.map { ($0.clipId, $0) })
        let scores = ASRABScorer.scoreAll(dataset: dataset, predictions: predMap)
        let reports = ASRABScorer.aggregate(scores)
        print("\n" + ASRABScorer.format(reports, title: "ASR A/B（真 whisper small, zh+简体）— 填充词 recall/precision"))

        // Persist for the record / re-scoring with the existing ASRABHarness CLI.
        let outDir = "Evaluation/Real"
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        try? enc.encode(dataset).write(to: URL(fileURLWithPath: "\(outDir)/manifest.json"))
        try? enc.encode(preds).write(to: URL(fileURLWithPath: "\(outDir)/predictions.json"))
        print("→ 写出 \(outDir)/manifest.json + predictions.json（可用 swift run ASRABHarness score 重跑）")
    }
}

private func stderr(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

/// Synthesize via `say`, convert to 16k mono WAV via `afconvert`. Falls back to `fallback` voice if the
/// primary yields an empty/tiny AIFF (voice not installed).
private func synth(_ text: String, voice: String, fallback: String, wav: String) throws {
    for v in [voice, fallback] where v.isEmpty == false {
        let aiff = wav + ".aiff"
        let sayP = Process(); sayP.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        sayP.arguments = ["-v", v, "-o", aiff, text]
        try? sayP.run(); sayP.waitUntilExit()
        let attrs = try? FileManager.default.attributesOfItem(atPath: aiff)
        if let size = attrs?[.size] as? Int, size > 1000 {
            let af = Process(); af.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
            af.arguments = ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav]
            try? af.run(); af.waitUntilExit()
            try? FileManager.default.removeItem(atPath: aiff)
            return
        }
    }
}

/// 16-bit PCM WAV → mono Float [-1,1] + sample rate (mirror of WhisperSmokeTest's reader).
private func readWav16(_ path: String) -> (samples: [Float], sampleRate: Double)? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    guard data.count > 44, data.prefix(4) == Data("RIFF".utf8) else { return nil }
    var sampleRate: UInt32 = 16000
    var channels: UInt16 = 1
    var bitsPerSample: UInt16 = 16
    var dataStart = 0
    var dataLen = 0
    var pos = 12
    while pos + 8 <= data.count {
        let id = data.subdata(in: pos..<(pos + 4))
        let size: UInt32 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: pos + 4, as: UInt32.self) }
        let body = pos + 8
        if id == Data("fmt ".utf8) {
            channels = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: body + 2, as: UInt16.self) }
            sampleRate = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: body + 4, as: UInt32.self) }
            bitsPerSample = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: body + 14, as: UInt16.self) }
        } else if id == Data("data".utf8) {
            dataStart = body
            dataLen = min(Int(size), data.count - body)
            break
        }
        pos = body + Int(size) + (Int(size) & 1)
    }
    guard bitsPerSample == 16, dataStart > 0 else { return nil }
    let ch = Int(channels)
    let frameCount = dataLen / (ch * 2)
    var floats = [Float](); floats.reserveCapacity(frameCount)
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress?.advanced(by: dataStart).assumingMemoryBound(to: Int16.self) else { return }
        for i in 0..<frameCount {
            var sum: Int32 = 0
            for c in 0..<ch { sum &+= Int32(base[i * ch + c]) }
            floats.append(Float(Double(sum) / (Double(ch) * 32768.0)))
        }
    }
    return (floats, Double(sampleRate))
}
