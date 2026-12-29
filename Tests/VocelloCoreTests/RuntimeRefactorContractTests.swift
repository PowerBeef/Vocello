import Foundation
import VocelloQwen3Core
@testable import QwenVoiceCore
import XCTest

final class RuntimeRefactorContractTests: XCTestCase {
    /// The steps in which 3.2.1 decoded. Others change the samples.
    func testCurrentConstrainedTierChunkDefaultsRemainExact() {
        for (mode, later) in [(GenerationMode.custom, 7), (.design, 14), (.clone, 14)] {
            XCTAssertEqual(
                StreamChunkPolicy.currentConstrainedTierDefault(for: mode),
                StreamChunkPolicy(
                    firstCodecFrames: 7,
                    laterCodecFrames: later,
                    pendingFrameLimit: later,
                    materializationLeadSteps: 0,
                    evaluationPolicy: .full
                )
            )
        }
    }

    /// This Mac runs only its own rule. The iPhone's engine doubles the later steps for every mode.
    func testLaterStepsOfBothPlatforms() {
        XCTAssertTrue(StreamChunkPolicy.keepsStepsOf321)
        for (mode, mac) in [(GenerationMode.custom, 7), (.design, 14), (.clone, 14)] {
            XCTAssertEqual(StreamChunkPolicy.laterFrames(after: 7, for: mode, as321: true), mac)
            XCTAssertEqual(StreamChunkPolicy.laterFrames(after: 7, for: mode, as321: false), 14)
        }
    }

    func testCurrentShippingDefaultChunkScheduleAndFacadeValidation() throws {
        let modePairs: [(GenerationMode, VocelloQwen3SynthesisMode)] = [
            (.custom, .customVoice),
            (.design, .voiceDesign),
            (.clone, .voiceClone),
        ]
        for (mode, facadeMode) in modePairs {
            for (interval, expectedFirst) in [(0.32, 4), (0.4, 5), (0.6, 7)] {
                let expectedLater = mode == .custom ? expectedFirst : expectedFirst * 2
                let policy = StreamChunkPolicy.currentShippingDefault(
                    for: mode,
                    effectiveStreamingInterval: interval
                )
                XCTAssertEqual(policy.firstCodecFrames, expectedFirst)
                XCTAssertEqual(policy.laterCodecFrames, expectedLater)
                XCTAssertEqual(policy.pendingFrameLimit, expectedLater)

                let facadeChunking = VocelloQwen3StreamChunkConfiguration(
                    firstCodecFrames: policy.firstCodecFrames,
                    laterCodecFrames: policy.laterCodecFrames,
                    pendingFrameLimit: policy.pendingFrameLimit,
                    materializationLeadSteps: policy.materializationLeadSteps,
                    evaluationPolicy: .full
                )
                let validated = try facadeChunking.validated(for: facadeMode)
                XCTAssertEqual(validated.firstCodecFrames, expectedFirst)
                XCTAssertEqual(validated.laterCodecFrames, expectedLater)
            }
        }
    }

    /// The Mac engine decodes only in the steps of 3.2.1 and refuses every other first step. The app and
    /// most commands name the interval of the app. `vocello bench` names none.
    func testEveryMacStartsWithAStepOf321() {
        let steps: [(NativeDeviceMemoryClass, named: Int, unnamed: Int)] = [
            (.floor8GBMac, 7, 7), (.mid16GBMac, 4, 5), (.highMemoryMac, 4, 5),
        ]
        for (device, named, unnamed) in steps {
            for (interval, expected) in [(GenerationSemantics.appStreamingInterval, named), (nil, unnamed)] as [(Double?, Int)] {
                let request = GenerationRequest(
                    mode: .custom, modelID: "pro_custom", text: "Words", outputPath: "/private/output.wav", shouldStream: true,
                    streamingInterval: interval, payload: .custom(speakerID: "aiden", deliveryStyle: nil)
                )
                let policy = NativeMemoryPolicyResolver.policy(deviceClass: device, mode: .custom, isBatch: false)
                let first = StreamChunkPolicy.currentShippingDefault(
                    for: .custom, effectiveStreamingInterval: NativeMemoryPolicyResolver.effectiveStreamingInterval(
                        requested: interval, request: request, policy: policy
                    )
                ).firstCodecFrames
                XCTAssertEqual(first, expected, "\(device), interval \(String(describing: interval))")
            }
        }
    }

    func testEvidenceProjectionIsCanonicalAndPrivacySafe() throws {
        let plan = makePlan()
        let first = try plan.evidenceIdentity.canonicalJSONData()
        let second = try plan.evidenceIdentity.canonicalJSONData()

        XCTAssertEqual(first, second)
        XCTAssertEqual(try plan.evidenceIdentity.canonicalDigest().count, 64)
        let encoded = try XCTUnwrap(String(data: first, encoding: .utf8))
        for privateValue in [
            "Private original text",
            "Private spoken text",
            "Private model text",
            "Private delivery",
            "/private/output.wav",
        ] {
            XCTAssertFalse(encoded.contains(privateValue))
        }
        XCTAssertTrue(encoded.contains("pro_custom_speed"))
        XCTAssertTrue(encoded.contains("originalTextUTF8ByteCount"))
    }

    func testRawPlansCannotEnterGenericDurableEncoders() {
        XCTAssertFalse(isEncodable(ProductGenerationPlan.self))
        XCTAssertFalse(isEncodable(CoreGenerationPlan.self))
        XCTAssertFalse(isEncodable(ProductOutputPlan.self))
        XCTAssertFalse(isEncodable(CoreConditioningPlan.self))
        XCTAssertTrue(isEncodable(GenerationEvidenceIdentity.self))
    }

    func testDependencyDigestsInvalidateOnlyTheirOwnedInputs() {
        let baseline = makePlan()
        let changedOutput = ProductGenerationPlan(
            originalText: baseline.originalText,
            spokenText: baseline.spokenText,
            core: baseline.core,
            output: ProductOutputPlan(
                destinationPath: "/private/other.wav",
                shouldStream: true,
                batchIndex: nil,
                batchTotal: nil,
                publicationPolicyVersion: 1
            ),
            quality: baseline.quality
        )

        XCTAssertEqual(
            baseline.dependencyIdentities.modelPreparation,
            changedOutput.dependencyIdentities.modelPreparation
        )
        XCTAssertEqual(
            baseline.dependencyIdentities.conditioning,
            changedOutput.dependencyIdentities.conditioning
        )
        XCTAssertEqual(
            baseline.dependencyIdentities.sampling,
            changedOutput.dependencyIdentities.sampling
        )
        XCTAssertEqual(
            baseline.dependencyIdentities.chunking,
            changedOutput.dependencyIdentities.chunking
        )
        XCTAssertEqual(
            baseline.dependencyIdentities.memory,
            changedOutput.dependencyIdentities.memory
        )
        XCTAssertNotEqual(
            baseline.dependencyIdentities.output,
            changedOutput.dependencyIdentities.output
        )
        XCTAssertNotEqual(
            baseline.dependencyIdentities.complete,
            changedOutput.dependencyIdentities.complete
        )
    }

    func testLengthFramedIdentityDoesNotAliasLegacySeparators() {
        let left = makePlan(
            conditioning: .custom(speakerID: "speaker|delivery", deliveryInstruction: "style")
        )
        let right = makePlan(
            conditioning: .custom(speakerID: "speaker", deliveryInstruction: "delivery|style")
        )

        XCTAssertNotEqual(
            left.dependencyIdentities.conditioning,
            right.dependencyIdentities.conditioning
        )
    }

    func testPlanValidationFailsClosedForModeAndBatchMismatches() throws {
        XCTAssertNoThrow(try makePlan().validated())

        let baseline = makePlan()
        let mismatchedCore = CoreGenerationPlan(
            generationID: baseline.core.generationID,
            mode: .clone,
            modelFacingText: baseline.core.modelFacingText,
            language: baseline.core.language,
            model: baseline.core.model,
            conditioning: baseline.core.conditioning,
            sampling: baseline.core.sampling,
            chunking: baseline.core.chunking,
            memory: baseline.core.memory
        )
        XCTAssertThrowsError(try mismatchedCore.validated()) { error in
            XCTAssertEqual(error as? RuntimeRefactorPlanError, .modeConditioningMismatch)
        }

        let invalidOutput = ProductOutputPlan(
            destinationPath: "/private/output.wav",
            shouldStream: true,
            batchIndex: 2,
            batchTotal: 1,
            publicationPolicyVersion: 1
        )
        XCTAssertThrowsError(try invalidOutput.validated()) { error in
            XCTAssertEqual(error as? RuntimeRefactorPlanError, .invalidBatchPosition)
        }
    }

    func testEvidenceDigestHasFixedCanonicalValue() throws {
        XCTAssertEqual(
            try makePlan().evidenceIdentity.canonicalDigest(),
            "85e4d0dceb8dfe78d0dc26c69419a52966aab536bb0a1bf35215880d90b32064"
        )
    }

    private func makePlan(
        conditioning: CoreConditioningPlan = .custom(
            speakerID: "aiden",
            deliveryInstruction: "Private delivery"
        )
    ) -> ProductGenerationPlan {
        let generationID = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        let stage = SamplingStage(temperature: 0.9, topP: 1, topK: 50, minP: 0)
        let core = CoreGenerationPlan(
            generationID: generationID,
            mode: conditioning.mode,
            modelFacingText: "Private model text",
            language: "english",
            model: CoreModelIdentity(
                modelID: "pro_custom_speed",
                repository: "mlx-community/model",
                revision: String(repeating: "a", count: 40),
                artifactVersion: "artifact-v1",
                integrityManifestDigest: String(repeating: "b", count: 64),
                runtimeProfileSignature: "runtime-profile"
            ),
            conditioning: conditioning,
            sampling: Qwen3SamplingPolicy(
                algorithmVersion: 2,
                effectiveSeed: 42,
                talker: stage,
                subtalker: stage,
                repetitionPenalty: 1.05,
                maximumCodecTokens: 2_048
            ),
            chunking: .currentConstrainedTierDefault(for: conditioning.mode),
            memory: RuntimeMemoryPolicy(
                tier: .floor8GBMac,
                clearCacheAfterGeneration: true,
                talkerKVGeneratedWindow: nil,
                retentionPolicy: .retainUntilIdle
            )
        )
        return ProductGenerationPlan(
            originalText: "Private original text",
            spokenText: "Private spoken text",
            core: core,
            output: ProductOutputPlan(
                destinationPath: "/private/output.wav",
                shouldStream: true,
                batchIndex: nil,
                batchTotal: nil,
                publicationPolicyVersion: 1
            ),
            quality: ProductQualityPolicy(reviewPolicyID: "fast", algorithmVersion: 3)
        )
    }

    private func isEncodable<T>(_ type: T.Type) -> Bool {
        type is any Encodable.Type
    }
}
