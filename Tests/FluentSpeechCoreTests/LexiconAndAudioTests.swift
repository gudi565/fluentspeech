import XCTest
@testable import FluentSpeechCore

final class LexiconAndAudioTests: XCTestCase {
    func testBundledPolarityLexiconLoads() {
        let lex = PolarityLexicon.loadBundled()
        XCTAssertFalse(lex.entries.isEmpty, "bundled polarity baseline must load")
        let happy = lex.lookup("开心")
        XCTAssertNotNil(happy)
        XCTAssertEqual(happy?.polarity, .positive)
    }

    func testMeanIntensity() {
        let lex = PolarityLexicon(entries: [
            PolarityEntry(word: "开心", polarity: .positive, intensity: 7),
            PolarityEntry(word: "难过", polarity: .negative, intensity: 6),
        ])
        XCTAssertEqual(lex.meanIntensity(over: ["开心", "难过", "中性词"]), 6.5, accuracy: 0.001)
        XCTAssertEqual(lex.meanIntensity(over: ["无"]), 0.0)
    }

    func testDLUTCSVImport() throws {
        let csv = "词语,情感分类,强度,极性\n开心,PA,7,1\n难过,NB,6,0\n愤怒,NA,8,0\n"
        let rows = try DLUTImporter.parse(data: Data(csv.utf8), filename: "lex.csv")
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].word, "开心")
        XCTAssertEqual(rows[0].categoryCode, "PA")
        XCTAssertEqual(EmotionCode.category(forCode: "PA"), .joy)
        XCTAssertEqual(EmotionCode.category(forCode: "NB"), .sorrow)
    }

    func testDLUTXlsxRejected() {
        XCTAssertThrowsError(try DLUTImporter.parse(data: Data(), filename: "lex.xlsx")) { error in
            guard case DLUTImportError.unsupportedFormat = error else {
                return XCTFail("expected unsupportedFormat, got \(error)")
            }
        }
    }

    // MARK: Audio / VAD

    func testRmsSilenceIsZero() {
        XCTAssertEqual(AudioMath.rms([Float](repeating: 0, count: 1024)), 0, accuracy: 1e-6)
    }

    func testRmsFullScaleIsOne() {
        let full = [Float](repeating: 1.0, count: 100)
        XCTAssertEqual(AudioMath.rms(full), 1.0, accuracy: 1e-3)
    }

    func testToDbScaling() {
        XCTAssertEqual(AudioMath.toDb(1.0), 0, accuracy: 1e-3)
        XCTAssertLessThan(AudioMath.toDb(0.1), -18)
    }

    func testAdaptiveVAD() {
        var vad = AdaptiveVAD(config: VADConfig(noiseEstimateMs: 100, marginDb: 18), sampleRate: 16000)
        // Feed a short quiet frame to establish a low noise floor.
        let quiet = [Float](repeating: 0.001, count: 1600)   // 100 ms @ 16k
        vad.ingest(frameRmsDb: AudioMath.toDb(AudioMath.rms(quiet)), frameSamples: quiet.count)
        // A loud frame should register as voice.
        let loud = [Float](repeating: 0.5, count: 1600)
        let loudDb = AudioMath.toDb(AudioMath.rms(loud))
        XCTAssertTrue(vad.isVoice(rmsDb: loudDb))
        // Near-silence should not.
        XCTAssertTrue(vad.isVoice(rmsDb: AudioMath.toDb(0.001)) == false)
    }
}
