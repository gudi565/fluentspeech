import Foundation
import FluentSpeechCore

// ASR A/B harness CLI — the #1 pre-launch gate (ARCHITECTURE.md §2.1).
//
// Decoupled from any ASR engine: you run ANY recognizer (in-process Whisper/Apple, an offline
// whisper-cli pass, a cloud API) to produce a predictions file, then this tool scores filler
// RECALL + PRECISION PER ACCENT. VAD false-negatives are surfaced in their own column so a bad
// segmentation reads as a VAD bug, not poor filler recall.
//
//   swift run ASRABHarness score \
//     --manifest Evaluation/Sample/manifest.json \
//     --predictions Evaluation/Sample/predictions.json
//
// Manifest:  { "clips": [ {id, file, accent, reference, referenceFillers} ] }
// Predictions: [ {clipId, transcript, vadFalseNegativeSegments} ]

struct CLIArgs {
    var manifest: String?
    var predictions: String?
    var out: String?
}

@main
struct ASRABHarness {
    static func main() {
        let args = parse(CommandLine.arguments.dropFirst())
        guard let manifestPath = args.manifest, let predPath = args.predictions else {
            print(usage); exit(EX_USAGE)
        }
        do {
            let dataset = try JSONDecoder().decode(ABDataset.self, from: Data(contentsOf: URL(fileURLWithPath: manifestPath)))
            let preds = try JSONDecoder().decode([ABPrediction].self, from: Data(contentsOf: URL(fileURLWithPath: predPath)))
            let predMap = Dictionary(preds.map { ($0.clipId, $0) }, uniquingKeysWith: { a, _ in a })

            var missing: [String] = []
            for c in dataset.clips where predMap[c.id] == nil { missing.append(c.id) }
            if !missing.isEmpty {
                FileHandle.standardError.write(Data("⚠️  缺少预测：\(missing.joined(separator: ", "))\n".utf8))
            }

            let scores = ASRABScorer.scoreAll(dataset: dataset, predictions: predMap)
            let reports = ASRABScorer.aggregate(scores)
            let md = ASRABScorer.format(reports)

            if let out = args.out {
                try md.write(toFile: out, atomically: true, encoding: .utf8)
                print("报告已写入 \(out)")
            } else {
                print(md)
            }

            // Exit non-zero if precision OR recall is below a sane gate per accent (configurable later).
            let gate: Double = 0.80
            let failed = reports.filter { $0.recall < gate || $0.precision < gate }
            if !failed.isEmpty {
                FileHandle.standardError.write(Data("❌ 未达门限 (recall≥\(gate) 且 precision≥\(gate))：\(failed.map { $0.accent }.joined(separator: ", "))\n".utf8))
                exit(EX_DATAERR)
            }
        } catch {
            FileHandle.standardError.write(Data("错误：\(error)\n".utf8))
            exit(EX_DATAERR)
        }
    }

    private static let usage = """
    用法: ASRABHarness score --manifest <manifest.json> --predictions <predictions.json> [--out <report.md>]
    """

    private static func parse(_ tokens: some Sequence<String>) -> CLIArgs {
        var a = CLIArgs(manifest: nil, predictions: nil, out: nil)
        var it = tokens.makeIterator()
        while let t = it.next() {
            switch t {
            case "--manifest": a.manifest = it.next()
            case "--predictions": a.predictions = it.next()
            case "--out": a.out = it.next()
            case "-h", "--help": print(usage); exit(EX_OK)
            default: break
            }
        }
        return a
    }
}
