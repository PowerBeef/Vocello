import CryptoKit
import Foundation
import QwenVoiceCore
import XCTest

/// A local crossover of previously marked, matching readings. No model,
/// player, History, replacement manifest or change to the original projects.
final class LongFormRejoinTests: XCTestCase {
    private struct Pair: Decodable {
        let ids: [String]
        let text: [String]
        let digests: [[String]]

        func sources(root: URL, pair: Int, first: Int, second: Int) throws -> [LongFormAssemblySegmentSource] {
            guard ids.count == 2, Set(ids).count == 2, text.count == 2,
                  text.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4_096 }),
                  digests.count == 2, digests.allSatisfy({ $0.count == 2 }),
                  Set(digests.joined()).count == 4 else { throw Failure.invalid }
            return try [first, second].enumerated().map { segment, arm in
                let url = root.appendingPathComponent("part-\(pair)-\(arm)-\(segment).wav")
                guard url.resolvingSymlinksInPath().path == url.path,
                      try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                      try SamplingTakeEvidence.sha256FileDigest(at: url) == digests[arm][segment]
                else { throw Failure.invalid }
                return LongFormAssemblySegmentSource(
                    segmentID: ids[segment], audioURL: url,
                    boundary: segment == 0 ? .sentence : .endOfText
                )
            }
        }
    }

    private struct Plan: Decodable {
        let schemaVersion: Int
        let pairs: [Pair]
    }

    private enum Failure: Error { case invalid }

    private struct Join: Encodable {
        let name: String
        let assembly: LongFormAssemblyEvidence
        let verdict: AudioQCReport.Verdict
        let algorithm: Int
        let warnings: [String]
    }

    func testPairBindsEachSectionToItsOwnDigestAndRejectsChangedInputs() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let digests = try [0, 1].map { arm in
            try [0, 1].map { segment in
                let file = root.appendingPathComponent("part-0-\(arm)-\(segment).wav")
                try Data([UInt8(arm), UInt8(segment)]).write(to: file)
                return try SamplingTakeEvidence.sha256FileDigest(at: file)
            }
        }
        let pair = Pair(ids: ["a", "b"], text: ["x", "y"], digests: digests)
        let sources = try pair.sources(root: root, pair: 0, first: 1, second: 0)
        XCTAssertEqual(sources.map(\.audioURL.lastPathComponent), ["part-0-1-0.wav", "part-0-0-1.wav"])
        XCTAssertEqual(sources.map(\.intendedPauseMilliseconds), [300, 0])
        try Data([0, 0]).write(to: sources[1].audioURL)
        XCTAssertThrowsError(try pair.sources(root: root, pair: 0, first: 1, second: 0))
        XCTAssertNoThrow(try pair.sources(root: root, pair: 0, first: 0, second: 1))
    }

    @concurrent func testPairedSectionsWithLocalFixture() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["VOCELLO_TEST_BENCH_FIXTURE"] else {
            throw XCTSkip("Requires a private pair of retained long-form readings")
        }
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        let parent = repository.appendingPathComponent("build/private/qc/multimodal", isDirectory: true)
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let planURL = root.appendingPathComponent("rejoin.json")
        let native = root.appendingPathComponent("native", isDirectory: true)
        guard environment["QVOICE_LEAD_ONLY"] == "1", RuntimeDebugGate.isEnabled(),
              AudioMarkingPolicy.resolvedEnabled(), root.deletingLastPathComponent().path == parent.path,
              planURL.resolvingSymlinksInPath().path == planURL.path,
              try planURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              !FileManager.default.fileExists(atPath: native.path)
        else { throw Failure.invalid }
        let input = try Data(contentsOf: planURL)
        let plan = try JSONDecoder().decode(Plan.self, from: input)
        guard plan.schemaVersion == 1, (1 ... 8).contains(plan.pairs.count) else { throw Failure.invalid }
        try FileManager.default.createDirectory(
            at: native, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        var joins: [Join] = []
        for (index, pair) in plan.pairs.enumerated() {
            for (first, second) in [(0, 0), (1, 1), (0, 1), (1, 0)] {
                let sources = try pair.sources(root: root, pair: index, first: first, second: second)
                let name = "join-\(index)-\(first)-\(second)"
                let output = native.appendingPathComponent(name + ".wav")
                let assembled = try await BoundedLongFormAssembler.assemble(
                    segments: sources, outputURL: output, provenanceModelID: "pro_custom_speed", provenanceMode: "custom"
                )
                _ = try pair.sources(root: root, pair: index, first: first, second: second)
                // Same pause allowance as a two-section Studio replacement.
                let pauses = pair.text.reduce(1) { $0 + PersistedWAVAudioQCAnalyzer.expectedPauseCount(in: $1) }
                let report = try PersistedWAVAudioQCAnalyzer.evaluate(url: output, expectedPauseCount: pauses)
                joins.append(Join(
                    name: name, assembly: assembled, verdict: report.verdict,
                    algorithm: report.algorithmVersion, warnings: report.flags
                ))
            }
        }
        guard try Data(contentsOf: planURL) == input else { throw Failure.invalid }
        let encoded = try JSONEncoder().encode(joins)
        let witness = Data(SHA256.hash(data: input)) + Data(SHA256.hash(data: encoded))
        try encoded.write(to: native.appendingPathComponent("joins.json"), options: .withoutOverwriting)
        try witness.write(to: native.appendingPathComponent("complete.sha256"), options: .withoutOverwriting)
    }
}
