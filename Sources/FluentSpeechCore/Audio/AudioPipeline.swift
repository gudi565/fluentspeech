import Foundation

// ARCHITECTURE.md §2.3 / §4 — audio math + adaptive VAD. The RT tap only memcpy's into the ring;
// VAD/segmentation run on the consumer side. These helpers are pure and unit-testable.

public struct VADConfig: Sendable, Equatable {
    public var silenceMs: Int          // ≥800 ms continuous silence finalizes a segment (Mandarin clause pauses)
    public var minSegmentMs: Int       // discard segments shorter than this (700ms avoids whisper empty-ctx hallucination)
    public var noiseEstimateMs: Int    // first 2 s estimates the noise floor
    public var marginDb: Double        // voice = RMS exceeds noiseFloor + margin
    public init(silenceMs: Int = 800, minSegmentMs: Int = 700, noiseEstimateMs: Int = 2000, marginDb: Double = 14) {
        self.silenceMs = silenceMs; self.minSegmentMs = minSegmentMs
        self.noiseEstimateMs = noiseEstimateMs; self.marginDb = marginDb
    }
}

public enum AudioMath {
    /// RMS over a buffer (linear amplitude).
    public static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for s in samples { sum += Double(s) * Double(s) }
        return Float((sum / Double(samples.count)).squareRoot())
    }

    public static func rms(samples: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sum: Double = 0
        for i in 0..<count { sum += Double(samples[i]) * Double(samples[i]) }
        return Float((sum / Double(count)).squareRoot())
    }

    public static func toDb(_ amp: Float) -> Double {
        20.0 * log10(Double(max(amp, 1e-7)))
    }
}

/// Adaptive voice-activity detector: noise floor estimated from the first `noiseEstimateMs` of
/// mic input (rolling RMS percentile); voice = RMS exceeds floor + marginDb. ARCHITECTURE.md §2.3.
public struct AdaptiveVAD: Sendable {
    public let config: VADConfig
    public private(set) var noiseFloorDb: Double = .infinity   // seeded from real ambient via warm-up min()
    private var estimatedSamples: Int = 0
    private let sampleRate: Double

    public init(config: VADConfig = VADConfig(), sampleRate: Double = 16000) {
        self.config = config
        self.sampleRate = sampleRate
    }

    public mutating func ingest(frameRmsDb: Double, frameSamples: Int) {
        let targetSamples = Int(config.noiseEstimateMs / 1000 * Int(sampleRate))
        estimatedSamples += frameSamples
        if estimatedSamples <= frameSamples {
            // First frame ever: seed the floor from real input (not a hardcoded guess) so it starts at
            // actual ambient instead of being frozen below it.
            noiseFloorDb = frameRmsDb
        } else if estimatedSamples <= targetSamples {
            // Warm-up: running MIN — loud speech can NEVER raise the floor. Settles to the quietest
            // frame in the warm-up window = true ambient.
            noiseFloorDb = min(noiseFloorDb, frameRmsDb)
        } else if frameRmsDb < noiseFloorDb + config.marginDb {
            // Post-warm-up: slow EMA fed ONLY by silence frames (~1s τ at the 20ms hop). Tracks
            // moving room tone without ever letting speech pollute the estimate.
            let alpha = 0.02
            noiseFloorDb = (1 - alpha) * noiseFloorDb + alpha * frameRmsDb
        }
    }

    public func isVoice(rmsDb: Double) -> Bool { rmsDb >= noiseFloorDb + config.marginDb }
}

// MARK: - RT-safe-ish bounded ring (scaffold)
//
// ARCHITECTURE.md §4.1/§4.2: the CoreAudio RT tap may ONLY memcpy into the ring — no allocation,
// no locking, no I/O, no continuation.yield. The production ring is TPCircularBuffer (lock-free SPSC,
// a C source target — README integration point #3). This pure-Swift ring is the compile-and-run
// scaffold: a fixed-capacity Float buffer guarded by os_unfair_lock (the critical section is a pair
// of pointer copies — far cheaper than a malloc, and no allocation on the RT path after warmup). The
// os_signpost RT-budget gate (§5 risk #5) enforces the real contract; swapping in TPCircularBuffer is
// a drop-in replacement for push/drain.

/// Drop-oldest when full (never blocks the RT thread). Overflow is reported so the consumer can emit
/// an observable `DroppedAudio` event (§4.3 — no silent loss).
final class AudioRing: @unchecked Sendable {
    private let capacity: Int
    private var buffer: UnsafeMutableBufferPointer<Float>
    private var head = 0      // write index (producer)
    private var tail = 0      // read index  (consumer)
    private var lockedCount = 0
    private var lock = os_unfair_lock_s()
    private var droppedTotal = 0
    private(set) var droppedFramesSinceLastDrain: Int = 0

    init(capacityFrames: Int) {
        self.capacity = capacityFrames
        let ptr = UnsafeMutableBufferPointer<Float>.allocate(capacity: capacityFrames)
        ptr.initialize(repeating: 0)
        self.buffer = ptr
    }
    deinit {
        buffer.deinitialize()
        buffer.deallocate()
    }

    /// Producer (RT thread). Copies `count` Float frames in. Drops oldest on overflow.
    func push(_ src: UnsafePointer<Float>, count: Int) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        var remaining = count
        var p = src
        while remaining > 0 {
            let space = capacity - lockedCount
            let n = min(remaining, space)
            for _ in 0..<n {
                buffer[head] = p.pointee
                head = (head + 1) % capacity
                p = p.advanced(by: 1)
            }
            lockedCount += n
            remaining -= n
            if remaining > 0 {            // full — drop oldest to make room
                let drop = min(remaining, lockedCount)
                tail = (tail + drop) % capacity
                lockedCount -= drop
                droppedFramesSinceLastDrain += drop
                droppedTotal += drop
            }
        }
    }

    /// Consumer (background Task). Drains available frames into `out` (truncates to `out.count`).
    /// Returns the number of frames actually drained.
    @discardableResult
    func drain(into out: UnsafeMutableBufferPointer<Float>) -> Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let n = min(out.count, lockedCount)
        for i in 0..<n {
            out[i] = buffer[tail]
            tail = (tail + 1) % capacity
        }
        lockedCount -= n
        return n
    }

    func consumeDroppedFrames() -> Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let d = droppedFramesSinceLastDrain
        droppedFramesSinceLastDrain = 0
        return d
    }

    /// Cumulative overflow across the capture lifetime (locked read).
    func cumulativeDroppedFrames() -> Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return droppedTotal
    }

    var available: Int { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return lockedCount }
}

// MARK: - Mic capture (AVAudioEngine tap → 16 kHz mono Float32 AudioChunk stream)
//
// INTEGRATION POINT (README #3): runs on a real Mac with a granted mic permission. The RT tap pushes
// hardware-format frames into `AudioRing`; a userInitiated consumer Task drains, resamples to 16 kHz
// mono Float32 via AVAudioConverter, and yields AudioChunks. Device-change / interruption observers
// (§4.1) are wired but pause-and-reconnect is handled by the caller via stop()/start().

#if canImport(AVFAudio)
import AVFAudio

public enum CaptureError: Error, LocalizedError {
    case noInputNode
    case converterUnavailable
    case notAuthorized
    public var errorDescription: String? {
        switch self {
        case .noInputNode: "未找到麦克风输入设备"
        case .converterUnavailable: "音频重采样器不可用"
        case .notAuthorized: "麦克风权限未授予"
        }
    }
}

/// Single-shot input feeder for AVAudioConverter (Sendable; convert() calls its block synchronously).
final class Feeder: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var fired = false
    init(buffer: AVAudioPCMBuffer) { self.buffer = buffer }
}

public final class AudioCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let ring: AudioRing
    private let targetSampleRate: Double = 16000
    private let chunkFrames: Int = 1600          // 100 ms at 16 kHz
    private let continuation: AsyncStream<AudioChunk>.Continuation
    public let chunks: AsyncStream<AudioChunk>
    /// Cumulative mic frames dropped to ring overflow — poll to surface a `DroppedAudio` event (§4.3).
    public var totalDroppedFrames: Int { ring.cumulativeDroppedFrames() }

    public init(ringCapacityFrames: Int = 16000 * 4) {   // ~4 s of 16k headroom
        self.ring = AudioRing(capacityFrames: ringCapacityFrames)
        var c: AsyncStream<AudioChunk>.Continuation!
        self.chunks = AsyncStream(bufferingPolicy: .bufferingNewest(8)) { c = $0 }
        self.continuation = c
    }

    public var pushedFrames: Int = 0   // diagnostic: frames the RT tap has pushed
    private var consumerTask: Task<Void, Never>?   // drain→resample loop; cancelled in stop()

    /// Begin capturing. Must be called off the RT thread. Requires `.granted` mic permission.
    public func start() throws {
        guard AVAudioApplication.shared.recordPermission == .granted else { throw CaptureError.notAuthorized }
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 else { throw CaptureError.noInputNode }
        Diag.log("[audio] tap install: hw \(hwFormat.sampleRate)Hz \(hwFormat.channelCount)ch → \(targetSampleRate)Hz")

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self,
                  let data = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            self.pushedFrames += frames   // diagnostic
            // memcpy-only on the RT thread (single channel → mono mix if needed)
            data.pointee.withMemoryRebound(to: Float.self, capacity: frames) { ptr in
                self.ring.push(ptr, count: frames)
            }
        }
        try engine.start()
        Diag.log("[audio] engine started")
        // Consumer Task: drain → resample → yield. Lives until stop().
        consumerTask = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.consume(from: hwFormat)
        }
    }

    /// Trigger the macOS mic permission prompt if not yet decided. `.granted` passes through; `.denied`
    /// returns false; `.undetermined` requests and awaits the user. AVAudioEngine's inputNode access
    /// does NOT reliably prompt — especially for unsigned `swift run` binaries — so request explicitly.
    public static func requestMicPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied:  return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default: return false
        }
    }

    public func stop() {
        consumerTask?.cancel()
        consumerTask = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        continuation.finish()
    }

    private func consume(from hwFormat: AVAudioFormat) async {
        guard let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate,
                                      channels: 1, interleaved: false) else {
            continuation.finish(); return
        }
        guard let converter = AVAudioConverter(from: hwFormat, to: dst) else {
            continuation.finish(); return
        }
        let chunkBytes = chunkFrames
        var accumulated: [Float] = []
        var startMs: Int64 = 0
        var loops = 0
        var yielded = 0

        while !Task.isCancelled {
            loops &+= 1
            if loops % 200 == 0 {   // ~1s heartbeat
                Diag.log("[audio] hb pushed=\(pushedFrames) avail=\(ring.available) yielded=\(yielded)")
            }
            // Drain whatever is available, in small bites, then resample.
            let avail = ring.available
            guard avail > 0 else {
                try? await Task.sleep(nanoseconds: 5_000_000); continue
            }
            var raw = [Float](repeating: 0, count: avail)
            let drained = raw.withUnsafeMutableBufferPointer { ring.drain(into: $0) }
            _ = ring.consumeDroppedFrames()   // drops surface via totalDroppedFrames (§4.3)
            if drained == 0 { continue }

            // Resample this bite to 16 kHz mono.
            guard let inBuffer = AVAudioPCMBuffer(pcmFormat: hwFormat, frameCapacity: AVAudioFrameCount(drained)) else { continue }
            inBuffer.frameLength = AVAudioFrameCount(drained)
            raw.withUnsafeMutableBufferPointer { src in
                guard let dstData = inBuffer.floatChannelData?[0] else { return }
                dstData.update(from: src.baseAddress!, count: drained)
            }
            let ratio = dst.sampleRate / hwFormat.sampleRate
            let outCap = max(1, Int(Double(drained) * ratio) + 32)
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: AVAudioFrameCount(outCap)) else { continue }
            // NO converter.reset(): AVAudioConverter is a streaming polyphase resampler whose FIR delay
            // line + phase accumulator must carry across bites. The old reset()+.endOfStream-per-bite
            // treated each ~21ms bite as a zero-padded standalone clip → leading-edge transient ~47x/sec.
            // .noDataNow lets convert() return partial output while keeping filter state for the next bite.
            let feeder = Feeder(buffer: inBuffer)
            let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
                if feeder.fired { outStatus.pointee = .noDataNow; return nil }
                feeder.fired = true
                outStatus.pointee = .haveData
                return feeder.buffer
            }
            var nsError: NSError?
            converter.convert(to: outBuffer, error: &nsError, withInputFrom: inputBlock)
            if let nsError { _ = nsError; continue }

            let produced = Int(outBuffer.frameLength)
            guard produced > 0, let samples = outBuffer.floatChannelData?[0] else { continue }
            for i in 0..<produced { accumulated.append(samples[i]) }
            while accumulated.count >= chunkBytes {
                let chunk = Array(accumulated.prefix(chunkBytes))
                accumulated.removeFirst(chunkBytes)
                yielded += 1
                continuation.yield(AudioChunk(samples: chunk, sampleRate: targetSampleRate, startMs: startMs))
                startMs += Int64(Double(chunkBytes) / targetSampleRate * 1000)
                Diag.log("[audio] chunk #\(yielded) ms\(startMs)")
            }
        }
    }
}
#endif
