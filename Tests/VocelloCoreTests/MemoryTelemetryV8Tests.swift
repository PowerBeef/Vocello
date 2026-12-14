import Foundation
@testable import QwenVoiceCore
import XCTest

final class MemoryTelemetryV8Tests: XCTestCase {
    func testBenchRunContextCurrentTakeFileRoundTripsAndClears() throws {
        BenchRunContext.clearCurrentTakeFile()
        defer { BenchRunContext.clearCurrentTakeFile() }

        try BenchRunContext.writeCurrentTakeFile(
            takeIndex: 7,
            cell: "clone/speed/medium/retained#2",
            intendedWarmState: "warm"
        )

        XCTAssertEqual(
            BenchRunContext.currentTakeFileNotes(),
            [
                "benchTakeIndex": "7",
                "benchCell": "clone/speed/medium/retained#2",
                "benchWarmState": "warm",
            ]
        )
        #if os(macOS)
        XCTAssertEqual(
            BenchRunContext.currentTakeFileURL.path,
            "/tmp/vocello-bench-current-take.json"
        )
        #endif

        BenchRunContext.clearCurrentTakeFile()
        XCTAssertNil(BenchRunContext.currentTakeFileNotes())
    }

    /// The current-take file sits at a fixed path any process can write, so
    /// only an internal-diagnostics build takes bench identity from it. A
    /// driver that announces its takes in this process stamps them in any
    /// build.
    func testOnlyAnInternalDiagnosticsBuildReadsTheCurrentTakeFile() throws {
        BenchRunContext.clearCurrentTakeFile()
        defer { BenchRunContext.clearCurrentTakeFile() }

        // Another process wrote the file.
        let planted = ["benchTakeIndex": "3", "benchCell": "custom/speed/short", "benchWarmState": "cold"]
        try JSONSerialization.data(withJSONObject: planted, options: [.sortedKeys])
            .write(to: BenchRunContext.currentTakeFileURL, options: .atomic)
        XCTAssertNil(BenchRunContext.currentTakeNotes(internalDiagnosticsAvailable: false))
        XCTAssertEqual(BenchRunContext.currentTakeNotes(internalDiagnosticsAvailable: true), planted)

        // A driver in this process announced its take.
        try BenchRunContext.writeCurrentTakeFile(takeIndex: 4, cell: "design/speed/short", intendedWarmState: "warm")
        let announced = ["benchTakeIndex": "4", "benchCell": "design/speed/short", "benchWarmState": "warm"]
        XCTAssertEqual(BenchRunContext.currentTakeNotes(internalDiagnosticsAvailable: false), announced)
        XCTAssertEqual(BenchRunContext.currentTakeNotes(internalDiagnosticsAvailable: true), announced)

        BenchRunContext.clearCurrentTakeFile()
        XCTAssertNil(BenchRunContext.currentTakeNotes(internalDiagnosticsAvailable: false))
        XCTAssertNil(BenchRunContext.currentTakeNotes(internalDiagnosticsAvailable: true))
    }

    func testSchemaV7RowDecodesWithoutV8MemoryPayload() throws {
        let json = """
        {
          "schemaVersion": 7,
          "generationID": "legacy-v7",
          "layer": "engine",
          "processName": "fixture",
          "processIdentifier": 1,
          "recordedAt": "2026-07-10T00:00:00Z",
          "stageMarks": [],
          "timingsMS": {},
          "counters": {},
          "notes": {}
        }
        """

        let decoded = try JSONDecoder().decode(
            GenerationTelemetryRecord.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(decoded.schemaVersion, 7)
        XCTAssertNil(decoded.memoryMetrics)
        XCTAssertNil(decoded.summary)
    }

    func testSummarySeparatesCaptureFamiliesAndKeepsAlignedBudgetSamples() {
        let samples = [
            sample(
                tMS: 0,
                kind: .start,
                footprint: 100,
                headroom: 500,
                gpu: 10,
                threadSucceeded: false
            ),
            sample(
                tMS: 5,
                kind: .boundary,
                boundary: "required",
                footprint: 145,
                headroom: 455,
                gpu: 40
            ),
            sample(
                tMS: 10,
                kind: .periodic,
                footprint: nil,
                headroom: nil,
                gpu: nil,
                memorySucceeded: false
            ),
            sample(
                tMS: 15,
                kind: .stop,
                footprint: 120,
                headroom: 480,
                gpu: 20
            ),
        ]
        let resource = ProcessResourceUsageDelta(
            userCPUTimeMS: 1,
            systemCPUTimeMS: 2,
            minorPageFaults: 3,
            majorPageFaults: 0,
            voluntaryContextSwitches: 4,
            involuntaryContextSwitches: 1,
            blockInputOperations: 0,
            blockOutputOperations: 0
        )

        let summary = NativeTelemetrySampler.summarize(
            samples: samples,
            stageMarks: [],
            targetIntervalNS: 5_000_000,
            processResourceUsage: resource,
            boundaryRequirements: [
                TelemetryBoundaryRequirement(name: "required-boundary", alternatives: ["required"]),
            ]
        )

        XCTAssertEqual(summary.processRole, .engine)
        XCTAssertEqual(summary.physFootprintStartMB, 100)
        XCTAssertEqual(summary.physFootprintEndMB, 120)
        XCTAssertEqual(summary.physFootprintPeakMB, 145)
        XCTAssertEqual(summary.physFootprintDeltaMB, 20)
        XCTAssertEqual(summary.headroomMinMB, 455)
        XCTAssertEqual(summary.memoryAtPeakPhysFootprint?.headroomMB, 455)
        XCTAssertEqual(summary.memoryAtMinimumHeadroom?.physFootprintMB, 145)
        XCTAssertEqual(summary.memoryAtPeakPhysFootprint?.gpuWorkingSetUsageRatio, 0.4)
        XCTAssertEqual(summary.captureCoverage?.memorySuccessfulSampleCount, 3)
        XCTAssertEqual(summary.captureCoverage?.memoryCaptureFailureCount, 1)
        XCTAssertEqual(summary.captureCoverage?.threadSuccessfulSampleCount, 3)
        XCTAssertEqual(summary.captureCoverage?.threadCaptureFailureCount, 1)
        XCTAssertEqual(summary.captureCoverage?.processResourceCaptureSucceeded, true)
        XCTAssertEqual(summary.resourceCaptureSucceeded, true)
        XCTAssertEqual(summary.boundaryCoverage?.missingBoundaryNames, [])
    }

    @concurrent func testSampleClocksShareOneInstantEvenWhenCapturesFinishOutOfOrder() async throws {
        let clock = NativeTelemetryClock()
        let before = clock.now().ns
        let captured = DispatchTime.now().uptimeNanoseconds
        let after = clock.now().ns
        let actual = clock.elapsed(atUptimeNS: captured)
        // The converted timestamps can differ by one nanosecond due to truncation.
        XCTAssertGreaterThanOrEqual(actual.ns + 1, before)
        XCTAssertLessThanOrEqual(actual.ns, after + 1)
        // A boundary completed while an earlier timer tick was preempted.
        // Reproduce the observed sub-millisecond separation in reverse call order.
        let tick = DispatchTime.now().uptimeNanoseconds + 1_000_000
        let boundary = clock.elapsed(atUptimeNS: tick + 24_083)
        let periodic = clock.elapsed(atUptimeNS: tick)
        XCTAssertEqual(boundary.ns, periodic.ns + 24_083)
        let sampler = NativeTelemetrySampler(clock: clock, sampleIntervalMS: 60_000)
        await sampler.start()
        await sampler.captureBoundary("after_model_load")
        let samples = await sampler.stop(stageMarks: []).samples
        XCTAssertEqual(samples.map(\.kind), [.start, .boundary, .stop])
        for sample in samples {
            let uptime = try XCTUnwrap(sample.capturedUptimeNS)
            let elapsed = try XCTUnwrap(sample.capturedElapsedNS)
            XCTAssertEqual(elapsed, clock.elapsed(atUptimeNS: uptime).ns)
            XCTAssertEqual(sample.tNS, elapsed)
            XCTAssertEqual(sample.tMS, Int(elapsed / 1_000_000))
        }
    }

    @concurrent func testKernelLedgerCatchesAnAllocationSpikeTheSamplesMiss() async throws {
        // A cadence far longer than the test, so only the start and stop samples
        // are taken and a transient spike lives and dies between them, as a short
        // allocation does between two 500 ms ticks (audit #3, #16).
        let sampler = NativeTelemetrySampler(
            clock: NativeTelemetryClock(),
            sampleIntervalMS: 60_000
        )
        await sampler.start()
        let spikeFootprintMB = try XCTUnwrap(
            try Self.withTransientAllocation(megabytes: 96) {
                IOSMemorySnapshot.capture().physFootprintMB
            }
        )
        let (summary, samples) = await sampler.stop(stageMarks: [])

        XCTAssertEqual(samples.map(\.kind), [.start, .stop])
        let sampledPeakMB = try XCTUnwrap(summary.physFootprintPeakMB)
        let kernelPeakMB = try XCTUnwrap(summary.kernelPhysFootprintPeakMB)
        XCTAssertLessThan(sampledPeakMB, spikeFootprintMB - 48, "the samples miss the spike")
        XCTAssertGreaterThanOrEqual(kernelPeakMB, spikeFootprintMB, "the kernel ledger does not")
        XCTAssertEqual(samples.last?.kernelPhysFootprintPeakMB, kernelPeakMB)
        XCTAssertEqual(
            summary.kernelPhysFootprintPeakStartMB,
            samples.first?.kernelPhysFootprintPeakMB
        )
        for sample in samples {
            XCTAssertGreaterThanOrEqual(
                try XCTUnwrap(sample.kernelPhysFootprintPeakMB),
                try XCTUnwrap(sample.physFootprintMB)
            )
        }
        XCTAssertNotNil(summary.graphicsFootprintEndMB)
        XCTAssertEqual(summary.graphicsFootprintEndMB, samples.last?.graphicsFootprintMB)
    }

    func testSimulatedLimitCannotRaiseRealHeadroomOrOverflow() {
        XCTAssertNil(IOSMemorySnapshot.explicitLimitBytes("0"))
        XCTAssertNil(IOSMemorySnapshot.explicitLimitBytes(String(UInt64.max)))
        XCTAssertEqual(IOSMemorySnapshot.explicitLimitBytes("3600"), 3_600 * 1_048_576)
        XCTAssertNil(IOSMemorySnapshot.clampedRemaining(real: nil, footprint: 500, limit: 3_600))
        XCTAssertEqual(IOSMemorySnapshot.clampedRemaining(real: 200, footprint: 500, limit: 3_600), 200)
        XCTAssertEqual(IOSMemorySnapshot.clampedRemaining(real: .max, footprint: 500, limit: 3_600), 3_100)
        XCTAssertEqual(IOSMemorySnapshot.clampedRemaining(real: .max, footprint: .max, limit: 3_600), 0)
    }

    func testKernelLedgersRoundTripThroughTheRawSampleAndSummary() throws {
        let first = TelemetrySample(
            tMS: 0,
            capturedElapsedNS: 0,
            capturedUptimeNS: 1_000_000_000,
            kind: .start,
            memoryCaptureSucceeded: true,
            residentMB: 90,
            physFootprintMB: 100,
            compressedMB: 10,
            headroomMB: nil,
            gpuAllocatedMB: 10,
            gpuRecommendedWorkingSetMB: 100,
            kernelPhysFootprintPeakMB: 150,
            graphicsFootprintMB: 8,
            threads: 4
        )
        let last = TelemetrySample(
            tMS: 5,
            capturedElapsedNS: 5_000_000,
            capturedUptimeNS: 1_005_000_000,
            kind: .stop,
            memoryCaptureSucceeded: true,
            residentMB: 95,
            physFootprintMB: 105,
            compressedMB: 10,
            headroomMB: nil,
            gpuAllocatedMB: 12,
            gpuRecommendedWorkingSetMB: 100,
            kernelPhysFootprintPeakMB: 400,
            graphicsFootprintMB: 9,
            unclampedHeadroomMB: 5_100,
            unclampedProcessLimitRemainingMB: 5_110,
            threads: 4
        )
        let decoded = try JSONDecoder().decode(
            TelemetrySample.self,
            from: JSONEncoder().encode(last)
        )
        XCTAssertEqual(decoded.kernelPhysFootprintPeakMB, 400)
        XCTAssertEqual(decoded.graphicsFootprintMB, 9)
        XCTAssertEqual(decoded.unclampedHeadroomMB, 5_100)
        XCTAssertEqual(decoded.unclampedProcessLimitRemainingMB, 5_110)
        let original = try JSONDecoder().decode(TelemetrySample.self, from: JSONEncoder().encode(first))
        XCTAssertNil(original.unclampedHeadroomMB)
        XCTAssertNil(original.unclampedProcessLimitRemainingMB)

        let summary = NativeTelemetrySampler.summarize(
            samples: [first, last],
            stageMarks: [],
            targetIntervalNS: 500_000_000
        )
        XCTAssertEqual(summary.kernelPhysFootprintPeakStartMB, 150)
        XCTAssertEqual(summary.kernelPhysFootprintPeakMB, 400)
        XCTAssertEqual(summary.graphicsFootprintEndMB, 9)
        // The sampled peak (105 MB) missed what the ledger saw inside the window.
        XCTAssertEqual(summary.physFootprintPeakMB, 105)

        // A sampler that could not read the ledgers leaves them absent.
        let legacy = NativeTelemetrySampler.summarize(
            samples: [sample(tMS: 0, kind: .start, footprint: 100, headroom: nil, gpu: 10)],
            stageMarks: [],
            targetIntervalNS: 500_000_000
        )
        XCTAssertNil(legacy.kernelPhysFootprintPeakMB)
        XCTAssertNil(legacy.graphicsFootprintEndMB)
    }

    func testPeriodicTicksSkipThreadsAndBoundaryCapturesReportTheirCost() {
        // Audit #3: periodic samples no longer enumerate threads, so they are
        // not thread-capture failures. Audit #65: each sample records its own
        // capture cost, and the summary totals the boundary captures the
        // generation path awaits inline.
        func sample(
            _ tMS: Int, _ kind: TelemetrySampleKind, threads: Bool?, costNS: UInt64?
        ) -> TelemetrySample {
            TelemetrySample(
                tMS: tMS,
                tNS: UInt64(tMS) * 1_000_000,
                kind: kind,
                boundary: kind == .boundary ? "fixture" : nil,
                captureSucceeded: true,
                threadCaptureSucceeded: threads,
                residentMB: 90,
                physFootprintMB: 100,
                compressedMB: 10,
                headroomMB: nil,
                gpuAllocatedMB: nil,
                gpuRecommendedWorkingSetMB: nil,
                captureDurationNS: costNS,
                threads: threads == true ? 8 : 0
            )
        }
        let summary = NativeTelemetrySampler.summarize(
            samples: [
                sample(0, .start, threads: true, costNS: 40_000),
                sample(5, .periodic, threads: nil, costNS: 9_000),
                sample(6, .boundary, threads: true, costNS: 30_000),
                sample(8, .boundary, threads: false, costNS: 50_000),
                sample(10, .periodic, threads: nil, costNS: 8_000),
                sample(15, .stop, threads: true, costNS: 45_000),
            ],
            stageMarks: [],
            targetIntervalNS: 5_000_000
        )
        XCTAssertEqual(summary.captureCoverage?.threadSuccessfulSampleCount, 3)
        XCTAssertEqual(summary.captureCoverage?.threadCaptureFailureCount, 1)
        XCTAssertEqual(summary.captureCoverage?.threadCoverageRatio, 0.75)
        XCTAssertEqual(summary.boundaryCaptureTotalNS, 80_000)

        let legacy = NativeTelemetrySampler.summarize(
            samples: [sample(0, .start, threads: true, costNS: nil)],
            stageMarks: [],
            targetIntervalNS: 5_000_000
        )
        XCTAssertNil(legacy.boundaryCaptureTotalNS)
    }

    func testEvidenceBandJudgesTheMeasuredBudgetNotAbsoluteFootprintOrMetal() throws {
        // Audit #68: a take's evidence band is its peak share of its own
        // process budget plus its minimum headroom.
        let policy = IOSMemoryBudgetPolicy.iPhoneShippingDefault
        XCTAssertEqual(policy.worstBand(headroomMinMB: 1_500, peakBudgetUtilization: 0.79), .healthy)
        XCTAssertEqual(policy.worstBand(headroomMinMB: 1_500, peakBudgetUtilization: 0.85), .guarded)
        XCTAssertEqual(policy.worstBand(headroomMinMB: 1_500, peakBudgetUtilization: 0.93), .critical)
        XCTAssertEqual(policy.worstBand(headroomMinMB: 700, peakBudgetUtilization: 0.5), .guarded)
        XCTAssertEqual(policy.worstBand(headroomMinMB: 300, peakBudgetUtilization: 0.5), .critical)
        XCTAssertNil(policy.worstBand(headroomMinMB: nil, peakBudgetUtilization: nil))

        func sample(
            footprint: Double, headroom: Double, remaining: Double?, kernelPeak: Double
        ) -> TelemetrySample {
            TelemetrySample(
                tMS: 0,
                residentMB: footprint,
                physFootprintMB: footprint,
                compressedMB: 0,
                headroomMB: headroom,
                gpuAllocatedMB: nil,
                gpuRecommendedWorkingSetMB: nil,
                kernelPhysFootprintPeakMB: kernelPeak,
                processLimitRemainingMB: remaining,
                threads: 0
            )
        }
        // The same-call remaining bytes win over the separate headroom reading.
        let sampled = try XCTUnwrap(NativeTelemetrySampler.peakBudgetUtilization([
            sample(footprint: 4_000, headroom: 2_000, remaining: 1_000, kernelPeak: 4_000),
            sample(footprint: 3_000, headroom: 3_000, remaining: 2_000, kernelPeak: 4_000),
        ]))
        XCTAssertEqual(sampled, 0.8, accuracy: 1e-9)
        // A kernel ledger that rose inside the window adds its exact peak over
        // the tightest budget: here 4,800 of 5,000.
        let exact = try XCTUnwrap(NativeTelemetrySampler.peakBudgetUtilization([
            sample(footprint: 4_000, headroom: 1_000, remaining: nil, kernelPeak: 4_000),
            sample(footprint: 4_100, headroom: 1_000, remaining: nil, kernelPeak: 4_800),
        ]))
        XCTAssertEqual(exact, 0.96, accuracy: 1e-9)
    }

    func testStagePeakCoversMemoryAlreadyActiveAtTheReset() throws {
        // Audit #3 part 2: MLX's peak setter can only reset to 0, so a stage's
        // exact peak is bounded below by the memory active at the reset and now.
        XCTAssertEqual(
            NativeMemoryPolicyResolver.stagePeak(peakSinceReset: 100, activeAtReset: 400, activeNow: 300),
            400
        )
        XCTAssertEqual(
            NativeMemoryPolicyResolver.stagePeak(peakSinceReset: 900, activeAtReset: 400, activeNow: 300),
            900
        )
        XCTAssertEqual(
            NativeMemoryPolicyResolver.stagePeak(peakSinceReset: 0, activeAtReset: 0, activeNow: 50),
            50
        )
        // A stage snapshot written without the opt-in has no stage peak, and
        // encodes without the key.
        let legacyJSON = #"{"activeMB":1,"cacheMB":2,"peakMB":3}"#
        let legacy = try JSONDecoder().decode(NativeMLXMemorySnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.stagePeakMB)
        let encoded = String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        XCTAssertFalse(encoded.contains("stagePeakMB"))
        XCTAssertEqual(
            try JSONDecoder().decode(NativeMLXMemorySnapshot.self, from: Data(encoded.utf8)),
            legacy
        )
    }

    func testFloorTiersSampleAtTheSixteenGigabyteCadence() {
        // Audit #3 part 4: the time periodic ticks save buys the floor tiers
        // the 250 ms cadence.
        for deviceClass in [NativeDeviceMemoryClass.floor8GBMac, .iPhonePro, .mid16GBMac] {
            XCTAssertEqual(NativeTelemetryMode.verbose.sampleIntervalMS(for: deviceClass), 250)
        }
        XCTAssertEqual(NativeTelemetryMode.verbose.sampleIntervalMS(for: .highMemoryMac), 100)
        XCTAssertNil(NativeTelemetryMode.off.sampleIntervalMS(for: .iPhonePro))
    }

    func testThreadCountReleasesTheThreadPortsItReceives() {
        let thread = mach_thread_self()
        defer { unsafe mach_port_deallocate(mach_task_self_, thread) }
        func sendReferences() -> mach_port_urefs_t {
            var references: mach_port_urefs_t = 0
            // mach_port_right_t(0) is MACH_PORT_RIGHT_SEND.
            unsafe XCTAssertEqual(
                mach_port_get_refs(mach_task_self_, thread, mach_port_right_t(0), &references),
                KERN_SUCCESS
            )
            return references
        }
        let before = sendReferences()
        for _ in 0..<100 {
            XCTAssertTrue(NativeTelemetrySampler.threadCount().succeeded)
        }
        XCTAssertEqual(sendReferences(), before)
    }

    func testLedgerBytesRequireAFilledNonNegativeField() {
        XCTAssertEqual(IOSMemorySnapshot.ledgerBytes(42, fieldOffset: 8, filledBytes: 16), 42)
        XCTAssertNil(IOSMemorySnapshot.ledgerBytes(42, fieldOffset: 12, filledBytes: 16))
        XCTAssertNil(IOSMemorySnapshot.ledgerBytes(42, fieldOffset: nil, filledBytes: 64))
        XCTAssertNil(IOSMemorySnapshot.ledgerBytes(-1, fieldOffset: 0, filledBytes: 64))
    }

    func testV8TypedMemoryEventsAndMLXCumulativePeaks() throws {
        let transition = MemoryBudgetTransitionMetadata(
            previousBand: .healthy,
            currentBand: .guarded,
            reason: "active_generation_sample"
        )
        let trim = MemoryTrimMetadata(
            level: .softTrim,
            reason: "post_generation_guarded",
            source: .postGeneration
        )
        let unload = MemoryUnloadMetadata(reason: "critical_memory_context")
        let marks = [
            NativeTelemetryStageMark(
                tMS: 1,
                stage: MemoryBudgetTransitionMetadata.stage,
                metadata: transition.dictionaryRepresentation
            ),
            NativeTelemetryStageMark(
                tMS: 2,
                stage: MemoryTrimMetadata.stage,
                metadata: trim.dictionaryRepresentation
            ),
            NativeTelemetryStageMark(
                tMS: 3,
                stage: MemoryUnloadMetadata.stage,
                metadata: unload.dictionaryRepresentation
            ),
        ]
        let record = GenerationTelemetryRecord(
            generationID: "memory-v8",
            layer: .engine,
            recordedAt: "2026-07-13T00:00:00Z",
            stageMarks: marks,
            mlxMemoryByStage: [
                "before_model_load": NativeMLXMemorySnapshot(activeMB: 5, cacheMB: 2, peakMB: 8),
                "after_generation": NativeMLXMemorySnapshot(activeMB: 12, cacheMB: 7, peakMB: 20),
            ]
        )

        let decoded = try JSONDecoder().decode(
            GenerationTelemetryRecord.self,
            from: JSONEncoder().encode(record)
        )

        XCTAssertEqual(decoded.schemaVersion, 8)
        XCTAssertEqual(
            decoded.memoryMetrics?.events.map(\.kind),
            [.budgetTransition, .trimAction, .unload]
        )
        XCTAssertEqual(decoded.memoryMetrics?.events.first?.previousPressureBand, .healthy)
        XCTAssertEqual(decoded.memoryMetrics?.events.first?.currentPressureBand, .guarded)
        XCTAssertEqual(decoded.memoryMetrics?.mlxCumulativePeakMB, 20)
        XCTAssertEqual(decoded.memoryMetrics?.mlxActivePeakMB, 12)
        XCTAssertEqual(decoded.memoryMetrics?.mlxCachePeakMB, 7)
        XCTAssertEqual(decoded.memoryMetrics?.mlxStageCount, 2)
    }

    func testRequiredEngineBoundariesIncludePrewarmAndFirstOutput() {
        let byName = Dictionary(
            uniqueKeysWithValues: TelemetryBoundaryRequirement.engineGeneration.map {
                ($0.name, $0.alternatives)
            }
        )

        XCTAssertEqual(byName["mode-preparation-start"], ["before_mode_preparation"])
        XCTAssertEqual(byName["mode-preparation-end"], ["after_mode_preparation"])
        XCTAssertEqual(byName["prewarm-start"], ["before_prewarm", "prewarm_skipped"])
        XCTAssertEqual(byName["prewarm-end"], ["after_prewarm", "prewarm_skipped"])
        XCTAssertEqual(byName["first-output"], ["first_chunk", "final_audio_materialized"])
        XCTAssertEqual(byName["final-audio-materialized"], ["final_audio_materialized"])
        XCTAssertEqual(
            byName["post-generation-memory-action-start"],
            ["post_generation", "before_post_generation_trim"]
        )
        XCTAssertEqual(
            byName["post-generation-memory-action-end"],
            ["post_generation", "post_generation_trim"]
        )
        XCTAssertEqual(byName["terminal"], [
            "terminal_success", "terminal_failure", "terminal_cancelled", "preparation_failed",
        ])
    }

    // MARK: - Bands on the measured process budget (RF-47)

    private func budgetSnapshot(
        footprintMiB: UInt64, remainingMiB: UInt64?, gpuMiB: UInt64? = nil
    ) -> IOSMemorySnapshot {
        let mib: UInt64 = 1_048_576
        return IOSMemorySnapshot(
            totalDeviceRAMBytes: 12 * 1_024 * mib,
            availableHeadroomBytes: remainingMiB.map { $0 * mib },
            residentBytes: footprintMiB * mib,
            physFootprintBytes: footprintMiB * mib,
            compressedBytes: 0,
            gpuAllocatedBytes: gpuMiB.map { $0 * mib },
            // What every iPhone reports, whatever its process limit.
            gpuRecommendedWorkingSetBytes: 8_192 * mib,
            hasUnifiedMemory: true,
            processLimitRemainingBytes: remainingMiB.map { $0 * mib }
        )
    }

    private func footprintBand(_ snapshot: IOSMemorySnapshot) -> IOSMemoryPressureBand {
        let policy = IOSMemoryBudgetPolicy.iPhoneShippingDefault
        return policy.context(appSnapshot: snapshot, reason: "test", source: "test").aggregatePressureBand
    }

    /// The two footprint bands are 4,500 and 5,200 MiB of a 6,144 MiB budget.
    /// A process that measures another budget gets the same shares of it, and
    /// one that measures none keeps the absolute bands.
    func testFootprintBandsFollowTheMeasuredProcessBudget() {
        // The reference budget: the bands themselves.
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 4_499, remainingMiB: 1_645)), .healthy)
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 4_500, remainingMiB: 1_644)), .guarded)
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 5_200, remainingMiB: 944)), .critical)

        // A 5,000 MiB budget: guarded from 3,663 MiB, critical from 4,232 MiB.
        // The absolute bands could never have fired critical under it.
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 3_600, remainingMiB: 1_400)), .healthy)
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 3_700, remainingMiB: 1_300)), .guarded)
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 4_300, remainingMiB: 700)), .critical)

        // An 8,192 MiB budget: guarded from 6,000 MiB.
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 5_900, remainingMiB: 2_292)), .healthy)
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 6_100, remainingMiB: 2_092)), .guarded)

        // No budget reading, or an implausibly small one: the absolute bands.
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 4_499, remainingMiB: nil)), .healthy)
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 4_500, remainingMiB: nil)), .guarded)
        XCTAssertEqual(footprintBand(budgetSnapshot(footprintMiB: 1_000, remainingMiB: 100)), .healthy)

        // A policy with no reference budget (the Mac's) never scales.
        let absolute = IOSMemoryBudgetPolicy(
            healthyHeadroomBytes: 1, guardedHeadroomBytes: 0, criticalGPUWorkingSetUsageRatio: 0.8,
            aggregateGuardedFootprintBytes: 4_500 * 1_048_576, aggregateCriticalFootprintBytes: 5_200 * 1_048_576
        )
        XCTAssertEqual(
            absolute.context(
                appSnapshot: budgetSnapshot(footprintMiB: 3_700, remainingMiB: 1_300), reason: "test", source: "test"
            ).aggregatePressureBand,
            .healthy
        )
    }

    /// The Metal ratio stays judged against Metal's recommended working set
    /// (8,192 MiB on every iPhone), whatever budget the process measures:
    /// judged against the measured budget it would cancel a running take at
    /// 80% of it, a trigger no iPhone has measured.
    func testTheMetalRatioStaysOnMetalsRecommendedWorkingSet() {
        let policy = IOSMemoryBudgetPolicy.iPhoneShippingDefault
        // 4,950 MiB is above 80% of a 6,144 MiB budget and 60% of 8,192 MiB.
        XCTAssertEqual(
            policy.band(for: budgetSnapshot(footprintMiB: 5_000, remainingMiB: 1_144, gpuMiB: 4_950)), .healthy
        )
        XCTAssertEqual(
            policy.band(for: budgetSnapshot(footprintMiB: 7_000, remainingMiB: 1_192, gpuMiB: 6_600)), .critical
        )
    }

    func testMacOSMemoryMetricsDoNotApplyIPhonePressureBands() {
        #if os(macOS)
        let samples = [
            sample(
                tMS: 0,
                kind: .start,
                footprint: 5_500,
                headroom: nil,
                gpu: 90
            ),
            sample(
                tMS: 1,
                kind: .stop,
                footprint: 5_600,
                headroom: nil,
                gpu: 95
            ),
        ]
        let summary = NativeTelemetrySampler.summarize(
            samples: samples,
            stageMarks: [],
            targetIntervalNS: 500_000_000
        )

        XCTAssertNil(GenerationMemoryMetrics.worstPressureBand(for: summary))
        XCTAssertNil(
            GenerationMemoryMetrics(
                summary: summary,
                stageMarks: [],
                mlxMemoryByStage: nil
            ).worstPressureBand
        )
        #endif
    }

    func testMetricKitMemoryExitDocumentIsTypedIdempotentAndBounded() throws {
        let foreground = MetricKitForegroundExitCounts(
            normal: 1,
            watchdog: 0,
            memoryResourceLimit: 2,
            badAccess: 0,
            illegalInstruction: 0,
            abnormal: 0
        )
        let background = MetricKitBackgroundExitCounts(
            normal: 0,
            watchdog: 0,
            memoryResourceLimit: 3,
            memoryPressure: 4,
            badAccess: 0,
            illegalInstruction: 0,
            abnormal: 0,
            taskTimeout: 0,
            cpuResourceLimit: 0,
            suspendedWithLockedFile: 0
        )
        let record = MetricKitMemoryExitSummaryRecord(
            kind: .metricPayload,
            intervalStart: "2026-07-12T00:00:00Z",
            intervalEnd: "2026-07-13T00:00:00Z",
            peakMemoryMB: 1_024,
            foregroundExitCounts: foreground,
            backgroundExitCounts: background
        )
        let initial = MetricKitMemoryExitSummaryDocument(updatedAt: "now", records: [])
        let repeated = initial.appending([record, record], updatedAt: "later", maximumRecordCount: 1)

        XCTAssertEqual(repeated.records.count, 1)
        XCTAssertEqual(repeated.records[0].memoryExitCounts?.kind, .memoryExit)
        XCTAssertEqual(repeated.records[0].memoryExitCounts?.source, .metricKit)
        XCTAssertEqual(repeated.records[0].memoryExitCounts?.total, 9)

        let encoded = try JSONEncoder().encode(repeated)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        XCTAssertNil(object["rawPayload"])
        XCTAssertNil(object["callStackTree"])
        XCTAssertLessThan(encoded.count, 8_192)
    }

    func testIOSMemoryQualificationPlanIsExactAndRejectsDrift() throws {
        let runID = "ios-memory-qualification-20260713-fixture"
        let data = try JSONEncoder().encode(IOSMemoryQualificationSpec(runID: runID))
        let raw = try XCTUnwrap(String(data: data, encoding: .utf8))
        let plan = try IOSMemoryQualificationSpec.decodeAndValidate(raw)

        XCTAssertEqual(plan.takes.count, 9)
        XCTAssertEqual(plan.takes.map(\.takeIndex), Array(1...9))
        XCTAssertEqual(
            plan.takes.map(\.cell),
            [
                "custom/speed/medium/retained#0",
                "custom/speed/medium/retained#1",
                "custom/speed/medium/retained#2",
                "design/speed/medium/retained#0",
                "design/speed/medium/retained#1",
                "design/speed/medium/retained#2",
                "clone/speed/medium/retained#0",
                "clone/speed/medium/retained#1",
                "clone/speed/medium/retained#2",
            ]
        )

        let drifted = IOSMemoryQualificationSpec(runID: runID, repetitionsPerMode: 2)
        XCTAssertThrowsError(try drifted.validate())
        XCTAssertThrowsError(try IOSMemoryQualificationSpec(runID: "bad/path").validate())
    }

    func testIOSMemoryQualificationFailureMarkerIsBoundedAndPrivacySafe() throws {
        let runID = "ios-memory-qualification-20260713-failure"
        let status = IOSMemoryQualificationFailureStatus(
            runID: runID,
            failedAt: "2026-07-13T07:00:00Z",
            failureCode: .telemetryValidationFailed,
            completedTakeCount: 4,
            failedTakeIndex: 5,
            failedCell: "design/speed/medium/retained#1"
        )
        try status.validate()

        let encoded = try JSONEncoder().encode(status)
        XCTAssertLessThanOrEqual(
            encoded.count,
            IOSMemoryQualificationFailureStatus.maximumEncodedBytes
        )
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        XCTAssertEqual(
            Set(object.keys),
            Set([
                "schemaVersion", "status", "runID", "policyID", "failedAt",
                "failureCode", "completedTakeCount", "expectedTakeCount",
                "failedTakeIndex", "failedCell",
            ])
        )
        for forbidden in [
            "error", "message", "prompt", "transcript", "voiceDescription",
            "path", "deviceName", "deviceIdentifier",
        ] {
            XCTAssertNil(object[forbidden])
        }

        let invalid = IOSMemoryQualificationFailureStatus(
            runID: runID,
            failedAt: "2026-07-13T07:00:00Z",
            failureCode: .generationFailed,
            completedTakeCount: 2,
            failedTakeIndex: 3,
            failedCell: "custom/speed/medium/not-a-real-cell"
        )
        XCTAssertThrowsError(try invalid.validate())
    }

    func testIOSMemoryQualificationTelemetryFailureCodesRemainBoundedAndTyped() throws {
        let codes: [IOSMemoryQualificationFailureCode] = [
            .takeIdentityUnavailable,
            .telemetryUnavailable,
            .telemetryRowCountInvalid,
            .telemetryIdentityInvalid,
            .telemetryFinishInvalid,
            .telemetryRunIdentityInvalid,
            .telemetryOutputInvalid,
            .telemetryMemoryEvidenceIncomplete,
            .telemetrySampleSidecarUnavailable,
            .telemetrySampleSidecarInvalid,
            .telemetryBoundaryIncomplete,
        ]

        for code in codes {
            let status = IOSMemoryQualificationFailureStatus(
                runID: "ios-memory-qualification-typed-failure",
                failedAt: "2026-07-14T12:00:00Z",
                failureCode: code,
                completedTakeCount: 0,
                failedTakeIndex: 1,
                failedCell: "custom/speed/medium/retained#0"
            )
            try status.validate()
            let data = try JSONEncoder().encode(status)
            XCTAssertLessThanOrEqual(
                data.count,
                IOSMemoryQualificationFailureStatus.maximumEncodedBytes
            )
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(code.rawValue))
        }
    }

    /// Reserve `megabytes` of anonymous memory, dirty one byte per page so all
    /// of it counts in the physical footprint, run `body`, then release it.
    private static func withTransientAllocation(
        megabytes: Int,
        _ body: () -> Double?
    ) throws -> Double? {
        var address: vm_address_t = 0
        let size = vm_size_t(megabytes * 1_048_576)
        guard unsafe vm_allocate(mach_task_self_, &address, size, VM_FLAGS_ANYWHERE) == KERN_SUCCESS,
              let pointer = unsafe UnsafeMutableRawPointer(bitPattern: UInt(address)) else {
            throw XCTSkip("could not reserve the transient allocation")
        }
        defer { unsafe vm_deallocate(mach_task_self_, address, size) }
        let pageSize = Int(getpagesize())
        for offset in stride(from: 0, to: Int(size), by: pageSize) {
            unsafe pointer.storeBytes(of: 0xA5, toByteOffset: offset, as: UInt8.self)
        }
        return body()
    }

    private func sample(
        tMS: Int,
        kind: TelemetrySampleKind,
        boundary: String? = nil,
        footprint: Double?,
        headroom: Double?,
        gpu: Double?,
        memorySucceeded: Bool = true,
        threadSucceeded: Bool = true
    ) -> TelemetrySample {
        TelemetrySample(
            tMS: tMS,
            tNS: UInt64(tMS) * 1_000_000,
            capturedElapsedNS: UInt64(tMS) * 1_000_000,
            capturedUptimeNS: 1_000_000_000 + UInt64(tMS) * 1_000_000,
            kind: kind,
            boundary: boundary,
            processRole: .engine,
            captureSucceeded: memorySucceeded,
            memoryCaptureSucceeded: memorySucceeded,
            threadCaptureSucceeded: threadSucceeded,
            headroomCaptureSucceeded: headroom != nil,
            metalCaptureSucceeded: gpu != nil,
            totalDeviceRAMMB: 8_192,
            residentMB: footprint.map { $0 - 10 },
            physFootprintMB: footprint,
            compressedMB: footprint.map { $0 / 10 },
            headroomMB: headroom,
            gpuAllocatedMB: gpu,
            gpuRecommendedWorkingSetMB: gpu == nil ? nil : 100,
            impliedProcessLimitMB: {
                guard let footprint, let headroom else { return nil }
                return footprint + headroom
            }(),
            gpuWorkingSetUsageRatio: gpu.map { $0 / 100 },
            threads: threadSucceeded ? 8 : 0,
            thermalState: "nominal"
        )
    }

    @MainActor
    func testPreviewRenderClockHandlesBothTimestampOrders() {
        func elapsed(_ player: Double, _ render: UInt64, _ observed: UInt64) -> Double? {
            AVLivePreviewAudioGraph.elapsed(
                playerSeconds: player, renderTick: render, observationTick: observed, seconds: { Double($0) / 8 }
            )
        }
        XCTAssertEqual(elapsed(1, 4, 6), 1.25)
        XCTAssertEqual(elapsed(1, 6, 4), 0.75)
        XCTAssertEqual(elapsed(1, .max, .max), 1)
        XCTAssertNil(elapsed(0.25, 6, 4))
        XCTAssertNil(elapsed(0.125, 6, 4))
        XCTAssertNil(elapsed(.nan, 5, 6))
    }

    @MainActor
    func testAppGenerationTimelineVerboseCompletionAndCancellationWriteAppSamples() async throws {
        let supportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-app-timeline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: supportDir) }

        let sink = GenerationTelemetryJSONLSink()
        let writeRow: @Sendable (GenerationTelemetryRecord, URL, String) async -> Void = {
            record, dir, subdirectory in
            let folder = dir
                .appendingPathComponent("diagnostics", isDirectory: true)
                .appendingPathComponent(subdirectory, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("generations.jsonl", isDirectory: false)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard var data = try? encoder.encode(record) else { return }
            data.append(0x0A)
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
        let writeRaw: @Sendable ([TelemetrySample], String, URL, String) async -> Void = {
            samples, generationID, dir, subdirectory in
            await sink.persistRawSamples(
                samples,
                generationID: generationID,
                appSupportDirectory: dir,
                subdirectory: subdirectory
            )
        }
        let timeline = AppGenerationTimeline(
            appSupportDirectoryProvider: { supportDir },
            telemetryEnabledProvider: { true },
            telemetryModeProvider: { .verbose },
            recordWriter: writeRow,
            rawSamplesWriter: writeRaw
        )

        let completedID = UUID()
        await timeline.recordSubmitted(id: completedID, mode: "custom")
        let key = completedID.uuidString
        timeline.recordEnqueuedFrames(id: key, frames: 4_411, rate: 24_000)
        timeline.recordEnqueuedFrames(id: key, frames: 7_919, rate: 24_000)
        XCTAssertFalse(timeline.needsNodeTiming(id: key))
        timeline.recordPlaybackScheduled(id: key, source: .liveStream, queuedChunks: 2, queuedAudioSeconds: 0.514)
        timeline.recordPreviewRouteChange(id: key, activatingSameOutput: true)
        XCTAssertTrue(timeline.needsNodeTiming(id: key))
        timeline.recordNodeProgress(id: key, secondsFromOrigin: .nan, route: .other, outputLatency: 0, ioDuration: 0)
        XCTAssertTrue(timeline.needsNodeTiming(id: key))
        timeline.recordNodeProgress(id: key, secondsFromOrigin: 30, route: .speaker, outputLatency: 0.005, ioDuration: 0.01)
        XCTAssertFalse(timeline.needsNodeTiming(id: key))
        await timeline.recordCompleted(
            id: completedID,
            mode: "custom",
            usedStreaming: true,
            finishReason: "completed",
            summary: nil
        )

        let cancelledID = UUID()
        await timeline.recordSubmitted(id: cancelledID, mode: "clone")
        timeline.recordEnqueuedFrames(id: cancelledID.uuidString, frames: 5, rate: 24_000)
        timeline.recordPreviewRouteChange(id: cancelledID.uuidString, activatingSameOutput: false)
        timeline.recordPreviewRouteChange(id: cancelledID.uuidString, activatingSameOutput: true)
        await timeline.recordFailed(id: cancelledID, finishReason: .cancelled)

        let appDir = supportDir
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent("app", isDirectory: true)
        let rowsText = try String(
            contentsOf: appDir.appendingPathComponent("generations.jsonl"),
            encoding: .utf8
        )
        let decoder = JSONDecoder()
        let records = try rowsText.split(separator: "\n").map { line in
            try decoder.decode(GenerationTelemetryRecord.self, from: Data(line.utf8))
        }
        XCTAssertEqual(records.count, 2)

        let completedRow = try XCTUnwrap(records.first { $0.generationID == completedID.uuidString })
        XCTAssertEqual(completedRow.layer, .app)
        let frames = try XCTUnwrap(completedRow.notes["previewEnqueueNSFramesHzV1"])
        XCTAssertEqual(frames.split(separator: "|").count, 2)
        XCTAssertTrue(frames.hasSuffix(",7919,24000"))
        XCTAssertEqual(completedRow.notes["previewRoute"], "speaker")
        XCTAssertEqual(completedRow.notes["previewOutputLatencyUS"], "5000")
        XCTAssertEqual(completedRow.notes["previewDiscontinuous"], "0")
        XCTAssertNil(completedRow.notes["previewNodeOriginEstimateNS"], "Reject a time before play()")
        XCTAssertEqual(completedRow.finishReason, "completed")
        XCTAssertNotNil(completedRow.summary)
        XCTAssertNotNil(completedRow.memoryMetrics)

        let cancelledRow = try XCTUnwrap(records.first { $0.generationID == cancelledID.uuidString })
        XCTAssertEqual(cancelledRow.layer, .app)
        XCTAssertEqual(cancelledRow.notes["previewDiscontinuous"], "1")
        XCTAssertNil(cancelledRow.notes["previewRoute"])
        XCTAssertEqual(cancelledRow.finishReason, "cancelled")
        XCTAssertNotNil(cancelledRow.summary)
        XCTAssertNotNil(cancelledRow.memoryMetrics)

        for id in [completedID, cancelledID] {
            let sidecarURL = appDir.appendingPathComponent("samples-\(id.uuidString).jsonl")
            XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
            let sidecarText = try String(contentsOf: sidecarURL, encoding: .utf8)
            XCTAssertTrue(sidecarText.contains("app_submit"))
            XCTAssertTrue(sidecarText.contains("app_terminal"))
        }

        let disabledDir = supportDir.appendingPathComponent("disabled", isDirectory: true)
        let disabledTimeline = AppGenerationTimeline(
            appSupportDirectoryProvider: { disabledDir },
            telemetryEnabledProvider: { false },
            telemetryModeProvider: { .verbose }
        )
        let ignoredID = UUID()
        await disabledTimeline.recordSubmitted(id: ignoredID, mode: "custom")
        await disabledTimeline.recordCompleted(
            id: ignoredID,
            mode: "custom",
            usedStreaming: true,
            finishReason: "completed",
            summary: nil
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: disabledDir.path))
    }
}
