import Foundation
import VocelloiOSPolicies
import XCTest

final class IOSLiveGenerationPerformancePolicyTests: XCTestCase {
    private let eightGiB: UInt64 = 8 * 1_073_741_824
    private let twelveGiB: UInt64 = 12 * 1_073_741_824

    func testMLXMetalSubmissionBudgetRaisesOpsAndMegabytesTogetherWithoutOverwriting() {
        XCTAssertEqual(IOSMLXMetalSubmissionBudget.maxOpsEnvironmentKey, "MLX_MAX_OPS_PER_BUFFER")
        XCTAssertEqual(IOSMLXMetalSubmissionBudget.maxMegabytesEnvironmentKey, "MLX_MAX_MB_PER_BUFFER")
        XCTAssertEqual(IOSMLXMetalSubmissionBudget.maxOpsPerBuffer, 160)
        XCTAssertEqual(IOSMLXMetalSubmissionBudget.maxMegabytesPerBuffer, 400)
        XCTAssertEqual(
            IOSMLXMetalSubmissionBudget.defaultEnvironmentEntries,
            [
                IOSMLXMetalSubmissionBudget.EnvironmentEntry(key: "MLX_MAX_OPS_PER_BUFFER", value: "160"),
                IOSMLXMetalSubmissionBudget.EnvironmentEntry(key: "MLX_MAX_MB_PER_BUFFER", value: "400"),
            ]
        )

        struct RecordedCall: Equatable {
            let key: String
            let value: String
            let overwrite: Int32
        }

        // Simulate POSIX setenv(..., overwrite) purely in memory so VocelloCoreTests
        // never mutates global environ under ThreadSanitizer.
        var env: [String: String] = ["MLX_MAX_OPS_PER_BUFFER": "96"]
        var calls: [RecordedCall] = []
        IOSMLXMetalSubmissionBudget.applyDefaultsIfUnset(gpuArchitectureName: "applegpu_g17p") { key, value, overwrite in
            calls.append(RecordedCall(key: key, value: value, overwrite: overwrite))
            if overwrite != 0 || env[key] == nil {
                env[key] = value
            }
            return 0
        }

        XCTAssertEqual(
            calls,
            [
                RecordedCall(key: "MLX_MAX_OPS_PER_BUFFER", value: "160", overwrite: 0),
                RecordedCall(key: "MLX_MAX_MB_PER_BUFFER", value: "400", overwrite: 0),
            ]
        )
        XCTAssertEqual(env["MLX_MAX_OPS_PER_BUFFER"], "96")
        XCTAssertEqual(env["MLX_MAX_MB_PER_BUFFER"], "400")
    }

    func testMLXMetalSubmissionBudgetAppliesOnlyToPreNAXPhoneGPUs() {
        // Pre-NAX phone GPUs (A17 Pro / A18 / A18 Pro): apply 160/400.
        for arch in ["applegpu_g16p", "applegpu_g17p", "APPLEGPU_G17P"] {
            XCTAssertTrue(
                IOSMLXMetalSubmissionBudget.shouldApplyRaisedBudget(gpuArchitectureName: arch),
                "expected raised budget on \(arch)"
            )
        }
        // NAX phone GPUs (A19 / A19 Pro and newer), M-series iPads/Macs, and malformed/nil values: fail closed.
        for arch in [
            nil,
            "",
            "unknown",
            "applegpu_g",
            "applegpu_gp",
            "applegpu_g0p",
            "applegpu_g18p",
            "applegpu_g19p",
            "applegpu_g13g",
            "applegpu_g14g",
            "applegpu_g15g",
            "applegpu_g16g",
            "applegpu_g17g",
            "applegpu_g15s",
            "applegpu_g15d",
        ] {
            XCTAssertFalse(
                IOSMLXMetalSubmissionBudget.shouldApplyRaisedBudget(gpuArchitectureName: arch),
                "expected native MLX defaults on \(String(describing: arch))"
            )
            var called = false
            IOSMLXMetalSubmissionBudget.applyDefaultsIfUnset(gpuArchitectureName: arch) { _, _, _ in
                called = true
                return 0
            }
            XCTAssertFalse(called, "setenv must not be invoked for \(String(describing: arch))")
        }
    }

    func testAnimationBudgetConservesOnEightGigabyteFloorAndExactMemoryBoundary() {
        XCTAssertTrue(
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: .nominal,
                isLowPowerModeEnabled: false,
                physicalMemoryBytes: eightGiB
            )
        )
        // Actual iOS ProcessInfo.physicalMemory on 8 GB iPhones reports ~7,644–7,681 MiB.
        let reportedEightGBPhoneBytes: UInt64 = 7_681 * 1_048_576
        XCTAssertTrue(
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: .nominal,
                isLowPowerModeEnabled: false,
                physicalMemoryBytes: reportedEightGBPhoneBytes
            )
        )
        XCTAssertTrue(
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: .nominal,
                isLowPowerModeEnabled: false,
                physicalMemoryBytes: IOSLiveGenerationAnimationBudget.floorMemoryCeilingBytes - 1
            )
        )
        XCTAssertFalse(
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: .nominal,
                isLowPowerModeEnabled: false,
                physicalMemoryBytes: IOSLiveGenerationAnimationBudget.floorMemoryCeilingBytes
            )
        )
    }

    func testAnimationBudgetKeepsFullAnimationsOnTwelveGigabyteNominalPhones() {
        XCTAssertFalse(
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: .nominal,
                isLowPowerModeEnabled: false,
                physicalMemoryBytes: twelveGiB
            )
        )
    }

    func testAnimationBudgetConservesOnHighMemoryDevicesUnderHeatOrLowPowerMode() {
        XCTAssertTrue(
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: .fair,
                isLowPowerModeEnabled: false,
                physicalMemoryBytes: twelveGiB
            )
        )
        XCTAssertTrue(
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: .serious,
                isLowPowerModeEnabled: false,
                physicalMemoryBytes: twelveGiB
            )
        )
        XCTAssertTrue(
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: .critical,
                isLowPowerModeEnabled: false,
                physicalMemoryBytes: twelveGiB
            )
        )
        XCTAssertTrue(
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: .nominal,
                isLowPowerModeEnabled: true,
                physicalMemoryBytes: twelveGiB
            )
        )
    }

    func testAnimationBudgetProcessInfoOverloadMatchesExplicitPredicate() {
        let info = ProcessInfo.processInfo
        XCTAssertEqual(
            IOSLiveGenerationAnimationBudget.shouldConserve(processInfo: info),
            IOSLiveGenerationAnimationBudget.shouldConserve(
                thermalState: info.thermalState,
                isLowPowerModeEnabled: info.isLowPowerModeEnabled,
                physicalMemoryBytes: info.physicalMemory
            )
        )
    }

    func testDisplayLinkFrameRateStepsDownOnlyDuringConservedLiveMirroring() {
        XCTAssertEqual(
            IOSLiveGenerationAnimationBudget.displayLinkFrameRate(
                isLiveMirroring: true,
                conserving: true
            ),
            IOSLiveGenerationAnimationBudget.DisplayLinkFrameRate(
                minimum: 2,
                maximum: 6,
                preferred: 4
            )
        )
        XCTAssertEqual(
            IOSLiveGenerationAnimationBudget.displayLinkFrameRate(
                isLiveMirroring: true,
                conserving: false
            ),
            IOSLiveGenerationAnimationBudget.DisplayLinkFrameRate(
                minimum: 8,
                maximum: 30,
                preferred: 15
            )
        )
        XCTAssertEqual(
            IOSLiveGenerationAnimationBudget.displayLinkFrameRate(
                isLiveMirroring: false,
                conserving: true
            ),
            IOSLiveGenerationAnimationBudget.standardDisplayLinkFrameRate
        )
        XCTAssertEqual(
            IOSLiveGenerationAnimationBudget.displayLinkFrameRate(
                isLiveMirroring: false,
                conserving: false
            ),
            IOSLiveGenerationAnimationBudget.standardDisplayLinkFrameRate
        )
    }
}
