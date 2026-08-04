import Foundation
import FluentSpeechCore

// WhisperSmokeTest — end-to-end verification of the real whisper.cpp bridge.
//
// Reads a 16 kHz mono 16-bit PCM WAV, runs it through CWhisperBackend.transcribe (the actual
// whisper_full C call), and prints the transcription + RTF. This is the definitive check that the
// XCFramework + modulemap + model path wiring all work: if real Chinese comes out, the whole M1
// chain is sound from audio → C → text.
//
// Usage:
//   WhisperSmokeTest <wavPath>                 # auto-resolve model via ModelManager
//   WhisperSmokeTest <modelPath> <wavPath>     # explicit model

@main
struct WhisperSmokeTest {
    static func main() async {
        let args = CommandLine.arguments
        let modelPath: String
        let wavPath: String
        if args.count >= 3 {
            modelPath = args[1]; wavPath = args[2]
        } else if args.count == 2 {
            wavPath = args[1]
            modelPath = ModelManager.shared.smallModelPath() ?? ""
        } else {
            stderr("用法: WhisperSmokeTest <wavPath>   (模型自动解析)\n      WhisperSmokeTest <modelPath> <wavPath>")
            exit(EX_USAGE)
        }

        guard FileManager.default.fileExists(atPath: modelPath) else {
            stderr("✗ 模型不存在: \(modelPath)\n  提示：模型应位于 ~/Library/Application Support/FluentSpeech/models/ggml-small.bin")
            exit(EX_DATAERR)
        }
        guard let (samples, sampleRate) = readWav16(wavPath) else {
            stderr("✗ 无法解析 16-bit PCM WAV: \(wavPath)\n  生成测试音频：say -v Tingting -o t.aiff \"...\" && afconvert -f WAVE -d LEI16@16000 -c 1 t.aiff t.wav")
            exit(EX_DATAERR)
        }

        let secs = Double(samples.count) / sampleRate
        print("模型 : \(modelPath)")
        print("音频 : \(samples.count) 样本 @ \(Int(sampleRate))Hz  (\(String(format: "%.1f", secs))s)")

        let seg = SpeechSegment(
            samples: samples, sampleRate: sampleRate,
            startMs: 0, endMs: Int64(secs * 1000)
        )

        do {
            let backend = try CWhisperBackend(modelPath: modelPath, formatVersion: "v1.7.4")
            let t0 = DispatchTime.now().uptimeNanoseconds
            let result = try backend.transcribe(seg)
            let t1 = DispatchTime.now().uptimeNanoseconds
            print("————— 转写 —————")
            print(result.text)
            print("——————————————")
            print("RTF(引擎报): \(String(format: "%.2f", result.rtf))   (<1 = 快于实时)")
            print("墙钟(含加载): \(String(format: "%.2f", Double(t1-t0)/1e9))s")

            // Core-loop check: feed the REAL whisper output through the filler matcher (the exact
            // production component AnalysisActor uses). If this fires on a filler-rich sentence,
            // the app's heart is beating: speech → whisper → filler detection.
            let tseg = TranscriptSegment(
                sessionId: UUID(), text: result.text,
                startMs: 0, endMs: Int64(secs * 1000), index: 0
            )
            let fr = FillerMatcher().match(segment: tseg)
            let words = fr.hits.map { "\($0.word)(\($0.kind))" }
            print("填充词检测: \(fr.hits.count) 个" + (words.isEmpty ? "" : " → " + words.joined(separator: " · ")))

            // Run the SAME audio through the full WhisperEngine path (VADSegmenter + executor + transcribe)
            // — exactly what the app does. If this yields empty where direct transcribe didn't, the bug is
            // in the engine wiring; /tmp/fsdiag.log will show whisper_full's return code (rc) + nSeg.
            print("————— 引擎路径(VAD+executor)—————")
            try? FileManager.default.removeItem(atPath: "/tmp/fsdiag.log")
            let engine = WhisperEngine(sessionId: UUID(), modelPath: modelPath)
            var feedChunks: [AudioChunk] = []
            var fidx = 0
            var fms: Int64 = 0
            while fidx < samples.count {
                let end = min(fidx + 1600, samples.count)
                feedChunks.append(AudioChunk(samples: Array(samples[fidx..<end]), sampleRate: sampleRate, startMs: fms))
                fms += 100
                fidx = end
            }
            let estream = AsyncStream<AudioChunk> { c in for ch in feedChunks { c.yield(ch) }; c.finish() }
            var finals = 0
            for await ev in engine.run(input: estream) {
                if case .final(let s) = ev { print("  FINAL: \(s.text)"); finals += 1 }
                if case .dropped(let a) = ev { print("  DROPPED \(a)ms") }
            }
            print("引擎路径产出 \(finals) 段（看 /tmp/fsdiag.log 里 [whisper] full rc= 行）")
            exit(EXIT_SUCCESS)
        } catch {
            stderr("✗ 转写失败: \(error)")
            exit(EX_SOFTWARE)
        }
    }
}

private func stderr(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

/// Parse a 16-bit PCM WAV → mono Float [-1,1] samples + sample rate. Downmixes stereo by averaging.
private func readWav16(_ path: String) -> (samples: [Float], sampleRate: Double)? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    guard data.count > 44, data.prefix(4) == Data("RIFF".utf8) else { return nil }

    var sampleRate: UInt32 = 16000
    var channels: UInt16 = 1
    var bitsPerSample: UInt16 = 16
    var dataStart = 0
    var dataLen = 0

    var pos = 12   // skip RIFF header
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
        pos = body + Int(size) + (Int(size) & 1)   // chunks are word-aligned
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
