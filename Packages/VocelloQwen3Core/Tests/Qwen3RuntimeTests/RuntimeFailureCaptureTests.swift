import Foundation
import VocelloMetal4Core
@testable import VocelloQwen3Core
import XCTest

final class RuntimeFailureCaptureTests: XCTestCase {
    func testAllocationMessagesClassifyAsAllocation() {
        let allocationMessages = [
            "Attempting to allocate 68719476736 bytes exceeding max buffer length.",
            "Resource limit exceeded.",
            "Out of memory while creating Metal buffer.",
        ]
        for message in allocationMessages {
            XCTAssertEqual(
                VocelloQwen3RuntimeFailure.classifying(runtimeMessage: message),
                .allocation,
                message
            )
        }
        XCTAssertEqual(VocelloQwen3RuntimeFailure.allocation.failureCode, .memoryPressure)
    }

    func testOtherMessagesClassifyAsRuntimeFailure() {
        let message = "Shader pipeline compilation error."
        XCTAssertEqual(VocelloQwen3RuntimeFailure.classifying(runtimeMessage: message), .mlx)
        XCTAssertEqual(VocelloQwen3RuntimeFailure.mlx.failureCode, .runtime)
    }

    func testMetal4ErrorClassificationMapping() {
        XCTAssertEqual(
            VocelloQwen3RuntimeFailure(metal4Error: .resourceCreationFailed("buffer")),
            .allocation
        )
        XCTAssertEqual(
            VocelloQwen3RuntimeFailure(metal4Error: .gpuExecutionFailed("fault")),
            .mlx
        )
        XCTAssertEqual(
            VocelloQwen3RuntimeFailure(metal4Error: .invalidInput("bad shape")),
            .mlx
        )
        XCTAssertEqual(
            VocelloQwen3RuntimeFailure(metal4Error: .shaderCompilationFailed("err")),
            .mlx
        )
    }

    func testUnleasedFailureUnloadRule() {
        XCTAssertTrue(
            VocelloQwen3Engine.unleasedFailureMarksModelForUnload(
                recorded: nil,
                error: VocelloQwen3RuntimeFailure.allocation
            )
        )
        XCTAssertFalse(
            VocelloQwen3Engine.unleasedFailureMarksModelForUnload(
                recorded: nil,
                error: VocelloQwen3RuntimeFailure.mlx
            )
        )
        XCTAssertFalse(
            VocelloQwen3Engine.unleasedFailureMarksModelForUnload(
                recorded: nil,
                error: CancellationError()
            )
        )
        XCTAssertTrue(
            VocelloQwen3Engine.unleasedFailureMarksModelForUnload(
                recorded: .mlx,
                error: CancellationError()
            )
        )
    }
}
