import Foundation
import VocelloiOSPolicies
import XCTest

final class IOSLiveGenerationPerformancePolicyTests: XCTestCase {
    private let eightGiB: UInt64 = 8 * 1_073_741_824
    private let twelveGiB: UInt64 = 12 * 1_073_741_824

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
