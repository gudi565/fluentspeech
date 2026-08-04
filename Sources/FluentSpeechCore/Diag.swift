import Foundation

/// Diagnostic logger writing (flushed) to /tmp/fsdiag.log. Survives `open`-launched apps (whose stdout
/// isn't captured anywhere readable) and isn't subject to stdout block-buffering. DIAGNOSTIC-ONLY —
/// strip once the live mic path is verified.
public enum Diag {
    private static let url = URL(fileURLWithPath: "/tmp/fsdiag.log")
    /// Off by default; set FLUENTSPEECH_DIAG=1 to write /tmp/fsdiag.log + segment dumps.
    private static let enabled = ProcessInfo.processInfo.environment["FLUENTSPEECH_DIAG"] != nil

    public static func log(_ s: String) {
        guard enabled else { return }
        let data = (s + "\n").data(using: .utf8) ?? Data()
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.synchronizeFile()   // flush to disk so we can read mid-run
            try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    /// Dump Float [-1,1] mono samples to a 16-bit PCM WAV — used to inspect what the resampler is
    /// actually feeding whisper, so we can smoke-test it offline.
    public static func dumpWav16(_ samples: [Float], _ sampleRate: Int, _ path: String) {
        guard enabled else { return }
        var d = Data()
        let n = samples.count
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        func tag(_ s: String) { d.append(contentsOf: s.utf8) }
        tag("RIFF"); u32(UInt32(36 + 2 * n)); tag("WAVE")
        tag("fmt "); u32(16); u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        tag("data"); u32(UInt32(2 * n))
        for f in samples {
            let v = max(-1.0, min(1.0, Double(f)))
            u16(UInt16(bitPattern: Int16(v * 32767)))
        }
        try? d.write(to: URL(fileURLWithPath: path))
    }
}
