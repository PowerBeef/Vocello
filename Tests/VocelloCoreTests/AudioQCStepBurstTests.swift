import Foundation
@testable import QwenVoiceCore
import XCTest

/// The 2026-09-13 clone-onset report: a 20 ms burst of quarter-scale steps
/// passed every whole-clip statistic and the slew-clamp click counter. The
/// limiter now measures the densest such cluster so the record carries it.
final class AudioQCStepBurstTests: XCTestCase {
    func testSmoothSpeechLikeSignalHasNoStepBurst() throws {
        var limiter = PCM16StreamLimiter()
        var output: [Int16] = []
        // 300 Hz tone at -6 dBFS: per-sample steps stay far below a quarter scale.
        let tone = (0 ..< 24_000).map { Float(0.5 * sin(2 * Double.pi * 300 * Double($0) / 24_000)) }
        limiter.append(tone, into: &output)
        XCTAssertEqual(limiter.metrics.stepBurstPeakCount, 0)
        XCTAssertNil(limiter.metrics.stepBurstPeakStartSample)
        let report = StreamingExecutionContext.makeAudioQCReport(
            metrics: limiter.metrics, sampleRate: 24_000, durationSeconds: 1, expectedPauseCount: 0
        )
        XCTAssertEqual(report.stepBurstPeakCount, 0)
        XCTAssertNil(report.stepBurstPeakStartMS)
    }

    func testAnOnsetBurstIsCountedAndLocatedAcrossChunkBoundaries() throws {
        var limiter = PCM16StreamLimiter()
        var output: [Int16] = []
        // Silence, then 30 alternating ±0.2 samples starting at sample 4000: the 29
        // interior steps are 0.4 (large, below the 0.42 slew clamp); the 0→0.2 and
        // 0.2→0 edges are 0.2 and do not count.
        var signal = [Float](repeating: 0, count: 4_000)
        signal += (0 ..< 30).map { $0.isMultiple(of: 2) ? Float(0.2) : Float(-0.2) }
        signal += [Float](repeating: 0, count: 20_000)
        // Split the burst across two appends so the window state must survive
        // the chunk boundary the streaming writer produces.
        limiter.append(Array(signal[0 ..< 4_010]), into: &output)
        limiter.append(Array(signal[4_010...]), into: &output)
        XCTAssertEqual(limiter.metrics.stepBurstPeakCount, 29)
        XCTAssertEqual(limiter.metrics.stepBurstPeakStartSample, 4_001)
        // The click counter never saw it: no step exceeded the slew clamp.
        XCTAssertEqual(limiter.metrics.slewLimitedSamples, 0)
        let report = StreamingExecutionContext.makeAudioQCReport(
            metrics: limiter.metrics, sampleRate: 24_000,
            durationSeconds: Double(signal.count) / 24_000, expectedPauseCount: 0
        )
        XCTAssertEqual(report.stepBurstPeakCount, 29)
        XCTAssertEqual(report.stepBurstPeakStartMS, 166)
        XCTAssertEqual(report.clickEvents, 0)
        // Two clusters 40 ms apart never merge into one window.
        var second = PCM16StreamLimiter()
        var out2: [Int16] = []
        var two = [Float](repeating: 0, count: 1_000)
        two += (0 ..< 10).map { $0.isMultiple(of: 2) ? Float(0.2) : Float(-0.2) }
        two += [Float](repeating: 0, count: 960)
        two += (0 ..< 12).map { $0.isMultiple(of: 2) ? Float(0.2) : Float(-0.2) }
        two += [Float](repeating: 0, count: 1_000)
        second.append(two, into: &out2)
        XCTAssertEqual(second.metrics.stepBurstPeakCount, 11)
        XCTAssertEqual(second.metrics.stepBurstPeakStartSample, 1_971)
    }

    func testABurstThatOpensTheTakeWarnsAndALaterOneDoesNot() throws {
        func report(burstAtSample offset: Int) -> AudioQCReport {
            var limiter = PCM16StreamLimiter()
            var output: [Int16] = []
            var signal = [Float](repeating: 0, count: offset)
            signal += (0 ..< 12).map { $0.isMultiple(of: 2) ? Float(0.2) : Float(-0.2) }
            signal += (0 ..< 24_000).map { Float(0.3 * sin(2 * Double.pi * 220 * Double($0) / 24_000)) }
            limiter.append(signal, into: &output)
            return StreamingExecutionContext.makeAudioQCReport(
                metrics: limiter.metrics, sampleRate: 24_000,
                durationSeconds: Double(signal.count) / 24_000, expectedPauseCount: 0
            )
        }
        // 11 steps 2 ms in: the fp16 first-chunk signature.
        let opening = report(burstAtSample: 48)
        XCTAssertEqual(opening.stepBurstPeakCount, 11)
        XCTAssertEqual(opening.stepBurstPeakStartMS, 2)
        XCTAssertTrue(opening.flags.contains("onset_step_burst"), "\(opening.flags)")
        XCTAssertEqual(opening.instabilityVerdict, .warn)
        XCTAssertEqual(opening.algorithmVersion, 10)
        // The same cluster at the plosive onset (150 ms) is recorded, not judged.
        let later = report(burstAtSample: 3_600)
        XCTAssertEqual(later.stepBurstPeakCount, 11)
        XCTAssertEqual(later.stepBurstPeakStartMS, 150)
        XCTAssertFalse(later.flags.contains("onset_step_burst"), "\(later.flags)")
        XCTAssertEqual(later.instabilityVerdict, .pass)
    }

    func testOlderRowsDecodeWithoutTheBurstFields() throws {
        let json = """
        {"algorithmVersion":6,"verdict":"pass","flags":[],"rmsDBFS":-20,"peak":0.5,"clippedSamples":0,
         "hotSamples":0,"nonFiniteSamples":0,"clickEvents":0,"longestSilenceMS":0,"durationSeconds":1.0}
        """
        let report = try JSONDecoder().decode(AudioQCReport.self, from: Data(json.utf8))
        XCTAssertEqual(report.stepBurstPeakCount, 0)
        XCTAssertNil(report.stepBurstPeakStartMS)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any]
        XCTAssertEqual(encoded?["stepBurstPeakCount"] as? Int, 0)
        // Pre-v8 rows carry no speaking-rate evidence, and none is encoded back.
        XCTAssertNil(report.speakingRateTextUnits)
        XCTAssertNil(report.secondsPerTextUnit)
        XCTAssertNil(encoded?["secondsPerTextUnit"])
        // Rows before the clustered click events (audit #85) carry none either.
        XCTAssertNil(report.clickEventCount)
        XCTAssertNil(report.clickEventsPerSecond)
        XCTAssertNil(encoded?["clickEventCount"])
    }
}

/// Audit #85 (additive on QC v8): the click bound counts slew-limited samples as a fraction of
/// the take, so its tolerance grew with take length (12 and 120 clamps per
/// second at 24 kHz). The limiter now clusters clamped samples into events and
/// the report publishes events per second, with a low-energy subcount.
final class AudioQCClickEventTests: XCTestCase {
    /// A 0.3 tone with `seams` full-scale jumps (+0.9 then back), each clamping
    /// two samples, the seams `spacing` samples apart, padded to `seconds`.
    private func toneWithSeams(seconds: Double, seams: Int, spacing: Int, quiet: Bool = false) -> [Float] {
        let count = Int(seconds * 24_000)
        var signal = (0 ..< count).map {
            quiet ? Float(0) : Float(0.3 * sin(2 * Double.pi * 220 * Double($0) / 24_000))
        }
        for seam in 0 ..< seams {
            let index = 2_400 + seam * spacing
            signal[index] = 0.95
            signal[index + 1] = -0.9
        }
        return signal
    }

    private func report(_ signal: [Float], chunk: Int? = nil) -> AudioQCReport {
        var limiter = PCM16StreamLimiter()
        var output: [Int16] = []
        if let chunk {
            var start = 0
            while start < signal.count {
                let end = min(signal.count, start + chunk)
                limiter.append(Array(signal[start ..< end]), into: &output)
                start = end
            }
        } else {
            limiter.append(signal, into: &output)
        }
        return StreamingExecutionContext.makeAudioQCReport(
            metrics: limiter.metrics, sampleRate: 24_000,
            durationSeconds: Double(signal.count) / 24_000, expectedPauseCount: 0
        )
    }

    func testClampedSamplesOfOneSeamAreOneEventAndTheCountIgnoresTakeLength() throws {
        let short = report(toneWithSeams(seconds: 2, seams: 2, spacing: 4_800))
        let long = report(toneWithSeams(seconds: 20, seams: 2, spacing: 4_800))
        XCTAssertGreaterThan(short.clickEvents, 2, "each seam clamps more than one sample")
        XCTAssertEqual(short.clickEvents, long.clickEvents)
        XCTAssertEqual(short.clickEventCount, 2)
        XCTAssertEqual(long.clickEventCount, 2)
        XCTAssertEqual(try XCTUnwrap(short.clickEventsPerSecond), 1.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(long.clickEventsPerSecond), 0.1, accuracy: 1e-9)
        XCTAssertEqual(short.algorithmVersion, 10, "observational fields leave the QC version")
        // Observational: no flag reads the events; the per-sample bound is unchanged.
        XCTAssertFalse(short.flags.contains("clicks"), "\(short.flags)")
    }

    func testSeamsFartherApartThanTheGapAreSeparateEventsAcrossChunks() {
        // The chunk boundary at sample 2450 falls between the first seam and the next.
        let near = report(toneWithSeams(seconds: 2, seams: 3, spacing: 120), chunk: 2_450)
        XCTAssertEqual(near.clickEventCount, 1, "seams 5 ms apart are one event")
        let far = report(toneWithSeams(seconds: 2, seams: 3, spacing: 480), chunk: 2_450)
        XCTAssertEqual(far.clickEventCount, 3, "seams 20 ms apart are three events")
    }

    func testAnEventOutOfSilenceIsLowEnergy() {
        let quiet = report(toneWithSeams(seconds: 1, seams: 1, spacing: 0, quiet: true))
        XCTAssertEqual(quiet.clickEventCount, 1)
        XCTAssertEqual(quiet.lowEnergyClickEventCount, 1)
        let loud = report(toneWithSeams(seconds: 1, seams: 1, spacing: 0))
        XCTAssertEqual(loud.clickEventCount, 1)
        XCTAssertEqual(loud.lowEnergyClickEventCount, 0)
    }

    func testASmoothTakeHasNoEvents() {
        let smooth = report(toneWithSeams(seconds: 1, seams: 0, spacing: 0))
        XCTAssertEqual(smooth.clickEvents, 0)
        XCTAssertEqual(smooth.clickEventCount, 0)
        XCTAssertEqual(smooth.lowEnergyClickEventCount, 0)
        XCTAssertEqual(try XCTUnwrap(smooth.clickEventsPerSecond), 0, accuracy: 1e-12)
    }
}

/// v8 (audit #10): every other Fast QC measure is amplitude-based, so the
/// 2026 canonical run-ons (a 14.96 s and a 15.12 s take of the medium script,
/// normally about 6.5 s) passed. The speaking-rate check relates the take's
/// length to its spoken text and warns.
final class AudioQCSpeakingRateTests: XCTestCase {
    private static let mediumScript =
        "The morning train slipped quietly out of the station, carrying a handful of sleepy travelers toward the coast."
    private static let chineseScript = "今天天气很好，红色的火车离开安静的车站，准时开往远处的城市。"
    private static let japaneseScript = "今日は天気がよく、赤い列車が静かな駅を出発して、遠くの町へ向かいます。"

    private func report(seconds: Double, text: String?) -> AudioQCReport {
        var limiter = PCM16StreamLimiter()
        var output: [Int16] = []
        let tone = (0 ..< Int(seconds * 24_000)).map {
            Float(0.3 * sin(2 * Double.pi * 220 * Double($0) / 24_000))
        }
        limiter.append(tone, into: &output)
        return StreamingExecutionContext.makeAudioQCReport(
            metrics: limiter.metrics,
            sampleRate: 24_000,
            durationSeconds: seconds,
            expectedPauseCount: 0,
            speakingRateText: text
        )
    }

    func testTextUnitsAreLettersAndDigitsAndTheScriptPicksTheClass() {
        XCTAssertEqual(
            AudioSpeakingRateQC.measure(Self.mediumScript),
            AudioSpeakingRateQC.Measurement(textUnits: 91, scriptClass: .alphabetic)
        )
        XCTAssertEqual(
            AudioSpeakingRateQC.measure(Self.chineseScript),
            AudioSpeakingRateQC.Measurement(textUnits: 27, scriptClass: .chinese)
        )
        XCTAssertEqual(
            AudioSpeakingRateQC.measure(Self.japaneseScript),
            AudioSpeakingRateQC.Measurement(textUnits: 32, scriptClass: .japanese)
        )
        XCTAssertEqual(
            AudioSpeakingRateQC.measure("안녕하세요 반갑습니다"),
            AudioSpeakingRateQC.Measurement(textUnits: 10, scriptClass: .korean)
        )
        // Accented letters count once; digits count; punctuation never does.
        XCTAssertEqual(
            AudioSpeakingRateQC.measure("Café 3.0!"),
            AudioSpeakingRateQC.Measurement(textUnits: 6, scriptClass: .alphabetic)
        )
        // A few CJK characters inside Latin text do not switch the class.
        XCTAssertEqual(AudioSpeakingRateQC.measure("Vocello 声")?.scriptClass, .alphabetic)
        XCTAssertNil(AudioSpeakingRateQC.measure(""))
        XCTAssertNil(AudioSpeakingRateQC.measure("…!? —"))
    }

    func testAnOrdinaryTakeReportsItsRateWithoutAFlag() throws {
        let qc = report(seconds: 6.5, text: Self.mediumScript)
        XCTAssertEqual(qc.algorithmVersion, 10)
        XCTAssertEqual(qc.speakingRateTextUnits, 91)
        XCTAssertEqual(try XCTUnwrap(qc.secondsPerTextUnit), 6.5 / 91, accuracy: 1e-12)
        XCTAssertFalse(qc.flags.contains("speaking_rate_slow"), "\(qc.flags)")
        XCTAssertEqual(qc.verdict, .pass)
    }

    func testTheCanonicalRunOnsWarnButNeverFail() {
        for seconds in [14.96, 15.12] {
            let qc = report(seconds: seconds, text: Self.mediumScript)
            XCTAssertTrue(qc.flags.contains("speaking_rate_slow"), "\(seconds): \(qc.flags)")
            XCTAssertEqual(qc.instabilityVerdict, .warn)
            XCTAssertEqual(qc.writtenOutputVerdict, .pass)
            XCTAssertEqual(qc.verdict, .warn)
        }
        // The Chinese run-on (17.28 s of a 27-character script) against a normal take.
        XCTAssertTrue(report(seconds: 17.28, text: Self.chineseScript).flags.contains("speaking_rate_slow"))
        XCTAssertFalse(report(seconds: 7.1, text: Self.chineseScript).flags.contains("speaking_rate_slow"))
        // A slow Japanese delivery below twice its median stays unflagged.
        XCTAssertFalse(report(seconds: 11.5, text: Self.japaneseScript).flags.contains("speaking_rate_slow"))
    }

    /// v9 (RF-53): a take far shorter than its script can be spoken (speech
    /// that ended early) fails, by script class; the bound is half the fastest
    /// human clip of the calibration corpora, and Japanese, which has none yet,
    /// is never judged.
    func testATakeFarTooShortForItsScriptFails() {
        let truncated = report(seconds: 0.32, text: Self.mediumScript)
        XCTAssertTrue(truncated.flags.contains("speaking_rate_fast"), "\(truncated.flags)")
        XCTAssertEqual(truncated.instabilityVerdict, .fail)
        XCTAssertEqual(truncated.verdict, .fail)
        // 91 units: the bound is 0.023 s per unit, 2.093 s.
        XCTAssertTrue(report(seconds: 2.0, text: Self.mediumScript).flags.contains("speaking_rate_fast"))
        for seconds in [2.2, 3.73, 6.5] {
            let qc = report(seconds: seconds, text: Self.mediumScript)
            XCTAssertFalse(qc.flags.contains("speaking_rate_fast"), "\(seconds): \(qc.flags)")
            XCTAssertEqual(qc.verdict, .pass, "\(seconds)")
        }
        // 27 characters at 0.085 s is 2.295 s; 10 syllables at 0.068 s is 0.68 s.
        XCTAssertTrue(report(seconds: 2.2, text: Self.chineseScript).flags.contains("speaking_rate_fast"))
        XCTAssertFalse(report(seconds: 2.4, text: Self.chineseScript).flags.contains("speaking_rate_fast"))
        XCTAssertTrue(report(seconds: 0.65, text: "안녕하세요 반갑습니다").flags.contains("speaking_rate_fast"))
        XCTAssertFalse(report(seconds: 0.72, text: "안녕하세요 반갑습니다").flags.contains("speaking_rate_fast"))
        XCTAssertNil(AudioSpeakingRateQC.fastSecondsPerUnit(for: .japanese))
        XCTAssertFalse(report(seconds: 0.3, text: Self.japaneseScript).flags.contains("speaking_rate_fast"))
        // Below the judged minimum the rate is reported, never judged.
        XCTAssertFalse(report(seconds: 0.05, text: "Hello there.").flags.contains("speaking_rate_fast"))
        XCTAssertFalse(report(seconds: 0.32, text: nil).flags.contains("speaking_rate_fast"))
    }

    /// Text that costs little time to say never makes a take look fast: a
    /// digit run counts once, a repeated letter at most twice and a lone
    /// Hangul compatibility letter not at all (review of 2026-11-11).
    func testTheFastBoundCountsOnlyUnitsThatTakeTimeToSay() {
        let revenue = "公司去年的营业收入是10000000000元"
        let korean = "회사의 올해 매출은 10000000000원입니다"
        let laugh = "진짜 웃기다ㅋㅋㅋㅋㅋㅋㅋㅋㅋㅋㅋㅋ"
        XCTAssertEqual(AudioSpeakingRateQC.measure(revenue)?.textUnits, 22)
        XCTAssertEqual(AudioSpeakingRateQC.conservativeUnits(in: revenue), 12)
        XCTAssertEqual(AudioSpeakingRateQC.conservativeUnits(in: korean), 13)
        XCTAssertEqual(AudioSpeakingRateQC.conservativeUnits(in: laugh), 5)
        XCTAssertEqual(AudioSpeakingRateQC.conservativeUnits(in: "Zzzzzzzzzzzzzzzzzzzz, said the sleeping dog quietly."), 28)
        XCTAssertEqual(AudioSpeakingRateQC.conservativeUnits(in: "1,000 and 2.5"), 7, "punctuation ends a digit run")
        XCTAssertEqual(AudioSpeakingRateQC.conservativeUnits(in: Self.mediumScript), 91)
        // 14 syllables read briskly (1.5 s) and a laugh pass; the old count
        // (22 and 23 units) would have refused the first two.
        XCTAssertFalse(report(seconds: 1.5, text: revenue).flags.contains("speaking_rate_fast"))
        XCTAssertTrue(report(seconds: 0.8, text: revenue).flags.contains("speaking_rate_fast"))
        XCTAssertFalse(report(seconds: 1.2, text: korean).flags.contains("speaking_rate_fast"))
        XCTAssertTrue(report(seconds: 0.6, text: korean).flags.contains("speaking_rate_fast"))
        XCTAssertFalse(report(seconds: 0.3, text: laugh).flags.contains("speaking_rate_fast"), "below the judged minimum")
    }

    func testVeryShortTextIsReportedButNotJudged() throws {
        let qc = report(seconds: 3, text: "Hello there.")
        XCTAssertEqual(qc.speakingRateTextUnits, 10)
        XCTAssertEqual(try XCTUnwrap(qc.secondsPerTextUnit), 0.3, accuracy: 1e-12)
        XCTAssertFalse(qc.flags.contains("speaking_rate_slow"), "\(qc.flags)")
        XCTAssertEqual(qc.verdict, .pass)
    }

    func testWithoutRequestTextTheRateIsAbsent() throws {
        let qc = report(seconds: 20, text: nil)
        XCTAssertNil(qc.speakingRateTextUnits)
        XCTAssertNil(qc.secondsPerTextUnit)
        XCTAssertFalse(qc.flags.contains("speaking_rate_slow"))
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(qc)) as? [String: Any]
        XCTAssertNil(encoded?["speakingRateTextUnits"])
        // With text, both fields reach the telemetry JSON and round-trip.
        let measured = report(seconds: 6.5, text: Self.mediumScript)
        let decoded = try JSONDecoder().decode(AudioQCReport.self, from: JSONEncoder().encode(measured))
        XCTAssertEqual(decoded.speakingRateTextUnits, 91)
        XCTAssertEqual(decoded.secondsPerTextUnit, measured.secondsPerTextUnit)
    }
}

/// Audit 2026-09-25, section 5.5: the Stage 0 constants stay in Swift, and a
/// Swift test asserts they equal the calibration record of their algorithm
/// version, `config/audio-qc-stage0-calibration.json`. The Python mirror is
/// pinned to the same record (`scripts/tests/test_audio_qc.py`), so neither
/// side reads the other's source.
final class AudioQCStage0CalibrationTests: XCTestCase {
    private typealias Thresholds = StreamingExecutionContext.AudioQCThresholds

    private func record() throws -> [String: Any] {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(
            contentsOf: repository.appendingPathComponent("config/audio-qc-stage0-calibration.json")
        )
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func constants() throws -> [String: Any] {
        try XCTUnwrap(try record()["constants"] as? [String: Any])
    }

    private func number(_ key: String, in parent: [String: Any]) throws -> NSNumber {
        try XCTUnwrap(parent[key] as? NSNumber, key)
    }

    private func table(_ key: String, in parent: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap(parent[key] as? [String: Any], key)
    }

    func testTheRecordCoversTheCurrentAlgorithmVersion() throws {
        let document = try record()
        XCTAssertEqual(document["algorithmVersion"] as? Int, AudioQCReport.currentAlgorithmVersion)
        XCTAssertEqual(document["calibration"] as? String, "legacy-unqualified")
    }

    func testLimiterConstantsEqualTheRecord() throws {
        let values = try constants()
        // Float32 constants against their decimal record: equal within Float32 precision.
        let floats: [(Float, String)] = [
            (PCM16StreamLimiter.ceiling, "ceiling"),
            (PCM16StreamLimiter.maxSingleSampleStep, "maxSingleSampleStep"),
            (PCM16StreamLimiter.releaseStepPerSample, "releaseStepPerSample"),
            (PCM16StreamLimiter.stepBurstStepThreshold, "stepBurstStepThreshold"),
            (PCM16StreamLimiter.clickEnvelopeCoefficient, "clickEnvelopeCoefficient"),
            (PCM16StreamLimiter.lowEnergyClickEnvelope, "lowEnergyClickEnvelope"),
            (PCM16StreamLimiter.silenceFloor, "silenceFloor"),
        ]
        for (value, key) in floats {
            let expected = try number(key, in: values).doubleValue
            XCTAssertEqual(Double(value), expected, accuracy: abs(expected) * 1e-6, key)
        }
        let integers: [(Int, String)] = [
            (PCM16StreamLimiter.stepBurstWindowSamples, "stepBurstWindowSamples"),
            (PCM16StreamLimiter.clickEventGapSamples, "clickEventGapSamples"),
            (PCM16StreamLimiter.interiorRunRecordFloorSamples, "interiorRunRecordFloorSamples"),
            (PCM16StreamLimiter.interiorRunRecordCap, "interiorRunRecordCap"),
        ]
        for (value, key) in integers {
            XCTAssertEqual(value, try number(key, in: values).intValue, key)
        }
    }

    func testReportThresholdsEqualTheRecord() throws {
        let values = try constants()
        let doubles: [(Double, String)] = [
            (Thresholds.silentFailDBFS, "silentFailDBFS"),
            (Thresholds.lowLevelWarnDBFS, "lowLevelWarnDBFS"),
            (Thresholds.clipFailFraction, "clipFailFraction"),
            (Thresholds.clickFailFraction, "clickFailFraction"),
            (Thresholds.clickWarnFraction, "clickWarnFraction"),
            (Thresholds.hotWarnFraction, "hotWarnFraction"),
            (Thresholds.dcOffsetWarn, "dcOffsetWarn"),
            (Thresholds.dcOffsetFail, "dcOffsetFail"),
            (Thresholds.onsetStepBurstWindowMS, "onsetStepBurstWindowMS"),
            (Thresholds.longContentSeconds, "longContentSeconds"),
        ]
        for (value, key) in doubles {
            XCTAssertEqual(value, try number(key, in: values).doubleValue, accuracy: 1e-12, key)
        }
        XCTAssertEqual(
            Thresholds.onsetStepBurstMinSteps, try number("onsetStepBurstMinSteps", in: values).intValue
        )
        let cadence = try table("cadencePauseMS", in: values)
        XCTAssertEqual(Thresholds.cadencePauseMS, try number("short", in: cadence).intValue)
        XCTAssertEqual(Thresholds.longContentCadencePauseMS, try number("long", in: cadence).intValue)
        let egregious = try table("egregiousMS", in: values)
        XCTAssertEqual(Thresholds.egregiousNoDeclaredPauseMS, try number("noDeclaredPause", in: egregious).intValue)
        XCTAssertEqual(
            Thresholds.egregiousDeclaredPauseOrLongMS, try number("declaredPauseOrLong", in: egregious).intValue
        )
        let suspicious = try table("suspiciousSingleMS", in: values)
        XCTAssertEqual(Thresholds.suspiciousNoDeclaredPauseMS, try number("noDeclaredPause", in: suspicious).intValue)
        XCTAssertEqual(Thresholds.suspiciousDeclaredPauseMS, try number("declaredPause", in: suspicious).intValue)
        XCTAssertEqual(Thresholds.suspiciousLongContentMS, try number("long", in: suspicious).intValue)
    }

    func testSpeakingRateBandsEqualTheRecord() throws {
        let bands = try table("speakingRateBands", in: try constants())
        let classes: [AudioSpeakingRateQC.ScriptClass] = [.alphabetic, .chinese, .japanese, .korean]
        XCTAssertEqual(Set(bands.keys), Set(classes.map(\.rawValue)))
        for scriptClass in classes {
            let band = try table(scriptClass.rawValue, in: bands)
            XCTAssertEqual(
                AudioSpeakingRateQC.slowSecondsPerUnit(for: scriptClass),
                try number("slowSecondsPerUnit", in: band).doubleValue,
                accuracy: 1e-12,
                scriptClass.rawValue
            )
            XCTAssertEqual(
                AudioSpeakingRateQC.minimumJudgedUnits(for: scriptClass),
                try number("minimumJudgedUnits", in: band).intValue,
                scriptClass.rawValue
            )
            // v9: the fast bound, null where the class has no human calibration.
            let fast = try XCTUnwrap(band["fastSecondsPerUnit"], scriptClass.rawValue)
            if let bound = AudioSpeakingRateQC.fastSecondsPerUnit(for: scriptClass) {
                XCTAssertEqual(bound, try XCTUnwrap(fast as? NSNumber).doubleValue, accuracy: 1e-12, scriptClass.rawValue)
            } else {
                XCTAssertTrue(fast is NSNull, scriptClass.rawValue)
            }
        }
    }
}

/// RF-53: a streamed take running on in silence stops as the failure Fast QC
/// would give it, judged on the PCM16 it already wrote.
final class RunawaySilenceTrackerTests: XCTestCase {
    private let rate = 24_000

    func testOnlyTheSilentSuffixAndItsBoundaryAreRead() {
        var tracker = RunawaySilenceTracker()
        // Use nonzero-based slices and a lazy collection to count actual reads.
        let chunk = [Int16](repeating: 0, count: rate) + [Int16.min, 32, -32, 0]
        var reads = 0
        tracker.observe(chunk[100...].lazy.map { sample in
            reads += 1
            return sample
        })
        XCTAssertTrue(tracker.sawAudio)
        XCTAssertEqual(tracker.trailingSilentSamples, 3)
        XCTAssertEqual(reads, 4)
        tracker.observe(chunk[100 ..< 200])
        XCTAssertEqual(tracker.trailingSilentSamples, 103)
        tracker.observe(chunk.suffix(0))
        XCTAssertEqual(tracker.trailingSilentSamples, 103)
    }

    func testEveryFourSampleCombinationAndSplitMatchesForwardScan() {
        let levels: [Int16] = [.min, -33, -32, 0, 32, 33, .max]
        for id in 0 ..< 2_401 {
            var digits = id
            let samples = (0 ..< 4).map { _ -> Int16 in
                defer { digits /= levels.count }
                return levels[digits % levels.count]
            }
            for split in 0 ... samples.count {
                var tracker = RunawaySilenceTracker()
                var sawAudio = false
                var trailing = 0
                for slice in [samples[..<split], samples[split...]] {
                    for sample in slice {
                        if abs(Int(sample)) > 32 {
                            sawAudio = true
                            trailing = 0
                        } else if sawAudio {
                            trailing += 1
                        }
                    }
                    tracker.observe(slice)
                    guard tracker.sawAudio == sawAudio, tracker.trailingSilentSamples == trailing else {
                        return XCTFail("Silence mismatch for case \(id) at split \(split)")
                    }
                }
            }
        }
    }

    func testLeadingSilenceNeverCountsAndSpeechResetsTheRun() {
        var tracker = RunawaySilenceTracker()
        tracker.observe([Int16](repeating: 0, count: rate * 5))
        XCTAssertFalse(tracker.sawAudio)
        XCTAssertEqual(tracker.trailingSilentSamples, 0, "silence before the first speech is not trailing")
        XCTAssertFalse(tracker.shouldStop(sampleRate: rate))
        tracker.observe([1_000] + [Int16](repeating: 0, count: rate * 2))
        XCTAssertEqual(tracker.trailingMilliseconds(sampleRate: rate), 2_000)
        tracker.observe([33])
        XCTAssertEqual(tracker.trailingSilentSamples, 0, "33 is above Fast QC's 0.001 floor")
        tracker.observe([Int16](repeating: 32, count: 10) + [Int16](repeating: -32, count: 10))
        XCTAssertEqual(tracker.trailingSilentSamples, 20, "at most 32 is below the floor at either scale")
    }

    func testTheStopComesOnlyPastThreeSecondsOfTrailingSilence() {
        var tracker = RunawaySilenceTracker()
        tracker.observe([5_000])
        tracker.observe([Int16](repeating: 0, count: rate * 3 - 1))
        XCTAssertFalse(tracker.shouldStop(sampleRate: rate), "2,999.96 ms: Fast QC still decides")
        tracker.observe([0])
        XCTAssertTrue(tracker.shouldStop(sampleRate: rate))
        XCTAssertEqual(tracker.trailingMilliseconds(sampleRate: rate), 3_000)
        // Above the larger egregious bound, so no take Fast QC accepts gets here.
        XCTAssertGreaterThan(RunawaySilenceTracker.stopSeconds * 1_000,
                             Double(StreamingExecutionContext.AudioQCThresholds.egregiousDeclaredPauseOrLongMS))
        XCTAssertGreaterThan(RunawaySilenceTracker.stopSeconds * 1_000,
                             Double(StreamingExecutionContext.AudioQCThresholds.egregiousNoDeclaredPauseMS))
        XCTAssertFalse(RunawaySilenceTracker().shouldStop(sampleRate: 0))
    }

    func testOnlyAStreamedTakeStopsAndItStopsWithTheRejection() {
        let speechThenSilence = [Int16](repeating: 4_000, count: 100) + [Int16](repeating: 0, count: rate * 3)
        var quality = RunawaySilenceTracker()
        XCTAssertNil(quality.observeChunk(speechThenSilence, streaming: false, sampleRate: rate))
        XCTAssertEqual(quality, RunawaySilenceTracker(), "a quality-first take is left to its final check")
        var streamed = RunawaySilenceTracker()
        XCTAssertNil(streamed.observeChunk(Array(speechThenSilence.dropLast(1)), streaming: true, sampleRate: rate))
        let stop = streamed.observeChunk([0], streaming: true, sampleRate: rate)
        XCTAssertEqual(stop?.failureCode, .audioQualityRejected)
        XCTAssertEqual(stop?.diagnosticDetail, "terminal_silence:3000ms")
    }

    /// The tracker and Fast QC share one floor: 32 is silent and 33 is not,
    /// on the persisted pass that judges a take.
    func testTheTrackersFloorIsTheOneFastQCJudgesSilenceBy() throws {
        func report(level: Int16) throws -> (AudioQCReport, RunawaySilenceTracker) {
            let samples = (0 ..< rate).map { Int16(8_000 * cos(2 * Double.pi * 220 * Double($0) / 24_000)) }
                + (0 ..< rate * 3).map { $0.isMultiple(of: 2) ? level : -level }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("floor-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            try AtomicPCM16WAVWriter.write(pcmSamples: samples, sampleRate: rate, outputURL: url)
            var tracker = RunawaySilenceTracker()
            tracker.observe(samples)
            return (try StreamingExecutionContext.makePersistedWAVAudioQCReport(at: url, expectedPauseCount: 0), tracker)
        }
        let (silent, silentTracker) = try report(level: 32)
        XCTAssertEqual(silent.trailingSilenceMS, 3_000)
        XCTAssertTrue(silentTracker.shouldStop(sampleRate: rate))
        XCTAssertEqual(silent.verdict, .fail, "both see three seconds of terminal silence")
        let (audible, audibleTracker) = try report(level: 33)
        XCTAssertEqual(audible.trailingSilenceMS, 0)
        XCTAssertFalse(audibleTracker.shouldStop(sampleRate: rate))
    }

    func testTheStopFailsAsTheTerminalSilenceRejection() {
        let error = StreamingExecutionContext.finalAudioQCRejectionError(flags: ["terminal_silence:3000ms"])
        XCTAssertEqual(error.failureCode, .audioQualityRejected)
        XCTAssertEqual(error.diagnosticDetail, "terminal_silence:3000ms")
        XCTAssertEqual(GenerationFailurePresentationReason(error), .audioQualityRejected)
    }
}

/// Fast QC v10 (RF-53): silent runs are judged on the take as written, before
/// the publication watermark, which lifts silent samples over the floor and
/// cuts silent runs apart; the published bytes keep the level and format.
final class AudioQCUnmarkedSilenceTests: XCTestCase {
    private let rate = 24_000

    private func wav(_ samples: [Int16]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("unmarked-silence-\(UUID().uuidString).wav")
        try AtomicPCM16WAVWriter.write(pcmSamples: samples, sampleRate: rate, outputURL: url)
        return url
    }

    private func tone(_ seconds: Double) -> [Int16] {
        // A cosine never lands within 32 LSB of zero at 220 Hz, so only the
        // gaps are silent.
        (0 ..< Int(seconds * Double(rate))).map { Int16(8_000 * cos(2 * Double.pi * 220 * Double($0) / 24_000)) }
    }

    func testAWatermarkInSilenceNoLongerHidesADropout() throws {
        // 2.5 s of digital silence between speech: an egregious dropout.
        let written = tone(1) + [Int16](repeating: 0, count: rate * 5 / 2) + tone(1)
        // The mark lifts a sample over the floor every 0.4 s of that silence.
        var marked = written
        for index in stride(from: rate + 9_600, to: rate * 7 / 2, by: 9_600) { marked[index] = 40 }
        let unmarkedURL = try wav(written)
        let markedURL = try wav(marked)
        defer {
            try? FileManager.default.removeItem(at: unmarkedURL)
            try? FileManager.default.removeItem(at: markedURL)
        }
        let markedOnly = try StreamingExecutionContext.makePersistedWAVAudioQCReport(
            at: markedURL, expectedPauseCount: 0)
        XCTAssertEqual(markedOnly.longestSilenceMS, 400, "read on the marked bytes the gap splits")
        XCTAssertFalse(markedOnly.flags.contains { $0.hasPrefix("dropout:2") }, "\(markedOnly.flags)")
        let unmarked = try StreamingExecutionContext.persistedLimiterMetrics(at: unmarkedURL)
        XCTAssertEqual(unmarked.longestInteriorSilentRunSamples, rate * 5 / 2)
        let report = try StreamingExecutionContext.makePersistedWAVAudioQCReport(
            at: markedURL, unmarkedSilenceMetrics: unmarked, expectedPauseCount: 0)
        XCTAssertTrue(report.flags.contains("dropout:2500ms"), "\(report.flags)")
        XCTAssertEqual(report.writtenOutputVerdict, .fail)
        XCTAssertEqual(report.longestSilenceMS, 2_500)
        // The level still comes from the published bytes.
        XCTAssertEqual(report.rmsDBFS, markedOnly.rmsDBFS)
    }

    /// The publication order itself: measured before the mark, judged after.
    func testPublicationMeasuresSilenceBeforeTheMarkAndJudgesAfterIt() async throws {
        let written = tone(1) + [Int16](repeating: 0, count: rate * 5 / 2) + tone(1)
        let url = try wav(written)
        defer { try? FileManager.default.removeItem(at: url) }
        var steps: [String] = []
        let report = try await StreamingExecutionContext.judgePublication(
            stagingURL: url,
            marks: true,
            mark: {
                steps.append("mark")
                var marked = written
                for index in stride(from: rate + 9_600, to: rate * 7 / 2, by: 9_600) { marked[index] = 40 }
                try AtomicPCM16WAVWriter.write(pcmSamples: marked, sampleRate: rate, outputURL: url)
            },
            judge: { unmarked in
                steps.append(unmarked == nil ? "judge without" : "judge with")
                return try StreamingExecutionContext.makePersistedWAVAudioQCReport(
                    at: url, unmarkedSilenceMetrics: unmarked, expectedPauseCount: 0)
            }
        )
        XCTAssertEqual(steps, ["mark", "judge with"])
        XCTAssertTrue(report.flags.contains("dropout:2500ms"), "\(report.flags)")
        steps.removeAll()
        let unmarked = try await StreamingExecutionContext.judgePublication(
            stagingURL: url, marks: false, mark: { steps.append("mark") },
            judge: { silence in
                steps.append(silence == nil ? "judge without" : "judge with")
                return try StreamingExecutionContext.makePersistedWAVAudioQCReport(
                    at: url, unmarkedSilenceMetrics: silence, expectedPauseCount: 0)
            })
        XCTAssertEqual(steps, ["judge without"], "an unmarked take is judged as it is")
        XCTAssertEqual(unmarked.longestSilenceMS, 400, "the spikes split the gap on the file itself")
    }

    func testOnAnUnmarkedFileBothReadingsAgree() throws {
        let written = tone(1) + [Int16](repeating: 0, count: rate) + tone(0.5) + [Int16](repeating: 0, count: rate / 2)
        let url = try wav(written)
        defer { try? FileManager.default.removeItem(at: url) }
        let alone = try StreamingExecutionContext.makePersistedWAVAudioQCReport(at: url, expectedPauseCount: 1)
        let silence = try StreamingExecutionContext.persistedLimiterMetrics(at: url)
        let withSilence = try StreamingExecutionContext.makePersistedWAVAudioQCReport(
            at: url, unmarkedSilenceMetrics: silence, expectedPauseCount: 1)
        XCTAssertEqual(alone, withSilence)
        XCTAssertEqual(withSilence.trailingSilenceMS, 500)
    }
}
