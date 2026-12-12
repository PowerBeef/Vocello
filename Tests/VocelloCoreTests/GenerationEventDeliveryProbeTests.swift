import Dispatch
import os
import XCTest
@testable import QwenVoiceCore

final class GenerationEventDeliveryProbeTests: XCTestCase {
    @concurrent func testRouterReportsActualHandoffForUnobservedAndCancelledSenders() async {
        let router = GenerationScopedEventRouter()
        let unobservedID = UUID()
        router.beginGeneration(unobservedID)
        let unobserved = await router.yield(Self.chunk(index: 0, generationID: unobservedID), for: unobservedID)
        XCTAssertFalse(unobserved)

        let id = UUID()
        let stream = router.stream(for: id, capacity: 1)
        router.beginGeneration(id)
        let accepted = await router.yield(Self.chunk(index: 0, generationID: id), for: id)
        XCTAssertTrue(accepted)
        let blocked = Task { @concurrent in await router.yield(Self.chunk(index: 1, generationID: id), for: id) }
        while router.snapshot(for: id).yielded < 2 { await Task.yield() }
        blocked.cancel()
        let cancelled = await blocked.value
        XCTAssertFalse(cancelled)
        XCTAssertEqual(router.snapshot(for: id).terminatedYields, 1)
        var consumer = stream.makeAsyncIterator()
        let first = await consumer.next()
        XCTAssertEqual(first, Self.chunk(index: 0, generationID: id))
        await router.yield(.failed("fixture"), for: id)
    }

    @concurrent func testBoundedGenerationStreamBackpressuresWithoutEvictingAudioOrTerminal() async {
        let router = GenerationScopedEventRouter()
        let generationID = UUID()
        let stream = router.stream(for: generationID, capacity: 1)
        router.beginGeneration(generationID)

        let producer = Task.detached { @concurrent in
            await router.yield(.progress(GenerationProgress(percent: 10, message: "one")), for: generationID)
            await router.yield(.progress(GenerationProgress(percent: 20, message: "two")), for: generationID)
            await router.yield(.failed("fixture"), for: generationID)
        }

        var received: [GenerationEvent] = []
        for await event in stream {
            received.append(event)
        }
        await producer.value
        let snapshot = router.snapshot(for: generationID)
        XCTAssertEqual(received, [
            .progress(GenerationProgress(percent: 10, message: "one")),
            .progress(GenerationProgress(percent: 20, message: "two")),
            .failed("fixture"),
        ])
        XCTAssertEqual(snapshot.yielded, 3)
        XCTAssertEqual(snapshot.accepted, 3)
        XCTAssertEqual(snapshot.droppedProgress, 0)
        XCTAssertEqual(snapshot.droppedTerminals, 0)
        XCTAssertEqual(snapshot.terminalYielded, 1)
        XCTAssertEqual(snapshot.terminalEnqueued, 1)
        XCTAssertTrue(snapshot.terminalDeliveryComplete)
        XCTAssertTrue(snapshot.accountingIsExact)
    }

    @concurrent func testPriorGenerationCannotOccupyNextGenerationBuffer() async {
        let router = GenerationScopedEventRouter()
        let oldID = UUID()
        let newID = UUID()
        let oldStream = router.stream(for: oldID, capacity: 1)
        let newStream = router.stream(for: newID, capacity: 1)
        router.beginGeneration(oldID)
        router.beginGeneration(newID)

        await router.yield(.progress(GenerationProgress(percent: 1, message: "old")), for: oldID)
        await router.yield(.failed("new-terminal"), for: newID)

        var newEvents: [GenerationEvent] = []
        for await event in newStream { newEvents.append(event) }
        XCTAssertEqual(newEvents, [.failed("new-terminal")])
        XCTAssertEqual(router.snapshot(for: newID).droppedTotal, 0)
        XCTAssertEqual(router.snapshot(for: newID).terminalEnqueued, 1)
        XCTAssertEqual(router.snapshot(for: oldID).yielded, 1)
        withExtendedLifetime(oldStream) {}
    }

    @concurrent func testConsumerTerminationBeforeTerminalIsReportedExactly() async {
        let router = GenerationScopedEventRouter()
        let generationID = UUID()
        let stream = router.stream(for: generationID, capacity: 4)
        router.beginGeneration(generationID)
        let consumer = Task { @concurrent in
            for await _ in stream {}
        }
        consumer.cancel()
        await consumer.value

        await router.yield(.failed("terminal-after-consumer"), for: generationID)

        let snapshot = router.snapshot(for: generationID)
        XCTAssertTrue(snapshot.consumerTerminatedBeforeTerminal)
        XCTAssertEqual(snapshot.yielded, 1)
        XCTAssertEqual(snapshot.unobserved, 1)
        XCTAssertEqual(snapshot.terminalYielded, 1)
        XCTAssertEqual(snapshot.terminalEnqueued, 0)
        XCTAssertFalse(snapshot.terminalDeliveryComplete)
        XCTAssertTrue(snapshot.accountingIsExact)
    }

    @concurrent func testStressRetainsEveryChunkAndTerminalUnderBackpressure() async {
        let router = GenerationScopedEventRouter()
        let generationID = UUID()
        let capacity = 1_001
        let stream = router.stream(for: generationID, capacity: capacity)
        router.beginGeneration(generationID)

        for index in 0..<1_000 {
            await router.yield(Self.chunk(index: index, generationID: generationID), for: generationID)
        }
        await router.yield(.completed(Self.result), for: generationID)

        var received: [GenerationEvent] = []
        for await event in stream { received.append(event) }
        let snapshot = router.snapshot(for: generationID)
        XCTAssertEqual(received.count, 1_001)
        XCTAssertEqual(received.last, .completed(Self.result))
        XCTAssertEqual(snapshot.yielded, 1_001)
        XCTAssertEqual(snapshot.accepted, 1_001)
        XCTAssertEqual(snapshot.droppedChunks, 0)
        XCTAssertEqual(snapshot.droppedTerminals, 0)
        XCTAssertEqual(snapshot.terminalEnqueued, 1)
        XCTAssertTrue(snapshot.accountingIsExact)
    }

    /// L13-06: a cancelled take yields `.cancelled` from its own cancelled task.
    /// With the consumer a full queue behind, that terminal must still reach it
    /// after the queued chunks; dropped, the consumer would wait forever and the
    /// store's `generate` would never return.
    @concurrent func testATerminalFromACancelledProducerIsNeverDroppedBehindAFullQueue() async {
        let router = GenerationScopedEventRouter()
        let generationID = UUID()
        let stream = router.stream(for: generationID, capacity: 2)
        router.beginGeneration(generationID)
        await router.yield(Self.chunk(index: 0, generationID: generationID), for: generationID)
        await router.yield(Self.chunk(index: 1, generationID: generationID), for: generationID)

        let terminal = GenerationEvent.cancelled(
            GenerationCancellationSummary(generationID: generationID, reason: .memoryPressure)
        )
        let producer = Task.detached { @concurrent in
            unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            await router.yield(terminal, for: generationID)
        }
        await producer.value

        let drained = Task { @concurrent () async -> [GenerationEvent] in
            var received: [GenerationEvent] = []
            for await event in stream { received.append(event) }
            return received
        }
        // Without the fix the drain parks forever; the watchdog turns that into a failure.
        let watchdog = Task { @concurrent in
            try? await Task.sleep(for: .seconds(10))
            drained.cancel()
        }
        let received = await drained.value
        watchdog.cancel()

        XCTAssertEqual(received, [
            Self.chunk(index: 0, generationID: generationID),
            Self.chunk(index: 1, generationID: generationID),
            terminal,
        ])
        let snapshot = router.snapshot(for: generationID)
        XCTAssertEqual(snapshot.yielded, 3)
        XCTAssertEqual(snapshot.accepted, 3)
        XCTAssertEqual(snapshot.terminatedYields, 0)
        XCTAssertEqual(snapshot.terminalEnqueued, 1)
        XCTAssertTrue(snapshot.terminalDeliveryComplete)
        XCTAssertTrue(snapshot.accountingIsExact)
    }

    // Exercise the same synchronous, off-pool producer boundary as the Metal actor.
    @concurrent private static func sendPreview(
        _ preview: Metal4PreviewDelivery,
        count: Int,
        id: UUID,
        attempted: OSAllocatedUnfairLock<Int>
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "test.preview.producer").async {
                do {
                    for index in 0 ..< count {
                        attempted.withLock { $0 += 1 }
                        try preview.send(Self.chunk(index: index, generationID: id))
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @concurrent func testPreviewDeliveryWakesBothSidesOfAPausedSubscription() async throws {
        // Two chunks can finish synthesis and park at drain. The third fills the
        // bridge too, leaving the synchronous callback blocked before it returns.
        for count in [2, 8] {
            for typed in [true, false] {
                let id = UUID()
                let ingress = GenerationCancellationIngress()
                let router = GenerationScopedEventRouter()
                let stream = router.stream(for: id, capacity: 1)
                router.beginGeneration(id)
                let attempted = OSAllocatedUnfairLock(initialState: 0)
                let preview = Metal4PreviewDelivery(capacity: 1) { @concurrent event, _ in
                    await router.yield(event, for: id)
                }
                let terminal = GenerationEvent.cancelled(.init(
                    generationID: id, reason: typed ? .memoryPressure : .user
                ))
                let producer = Task { @concurrent in
                    do {
                        try await preview.run(ingress: ingress) { @concurrent in
                            try await Self.sendPreview(preview, count: count, id: id, attempted: attempted)
                        }
                        XCTFail("Cancelled preview returned normally")
                    } catch is CancellationError {
                        await router.yield(terminal, for: id)
                    } catch {
                        XCTFail("Unexpected preview error: \(error)")
                    }
                }
                let started = ContinuousClock.now
                while (router.snapshot(for: id).yielded < 2 || attempted.withLock({ $0 }) < min(count, 3)),
                      started.duration(to: .now) < .seconds(3) {
                    try await Task.sleep(for: .milliseconds(1))
                }
                XCTAssertEqual(attempted.withLock { $0 }, min(count, 3))
                XCTAssertEqual(router.snapshot(for: id).yielded, 2)
                let coordinator = ActiveGenerationCoordinator()
                let registration = try await coordinator.register(
                    cancel: { reason in ingress.request(reason) },
                    waitForTermination: { @concurrent in await producer.value }
                )
                let pressure = NativeMemoryPressureResponseExecutor(
                    recordObservation: { @concurrent _ in },
                    cancelActiveGeneration: { @concurrent reason in await coordinator.cancelCurrent(reason: reason) },
                    trim: { @concurrent _, _ in
                        // The synchronous Metal producer owns its queue until
                        // cancellation. Soft trim must not hold up the monitor.
                        await producer.value
                    }
                )
                let shutdown = Task { @concurrent in
                    await pressure.execute(level: .softTrim, reason: "warning")
                    if typed {
                        await pressure.execute(level: .hardTrim, reason: "critical")
                    } else {
                        producer.cancel()
                    }
                    await pressure.finishPendingSoftTrim()
                }
                let cancelled = ContinuousClock.now
                while router.snapshot(for: id).terminalEnqueued == 0,
                      cancelled.duration(to: .now) < .seconds(3) {
                    try await Task.sleep(for: .milliseconds(1))
                }
                let snapshot = router.snapshot(for: id)
                guard snapshot.terminalEnqueued == 1 else {
                    producer.cancel()
                    let cleanup = Task { @concurrent in for await _ in stream {} }
                    cleanup.cancel()
                    return XCTFail("Teardown required a consumer")
                }
                await producer.value
                await shutdown.value
                let reason = await coordinator.finish(registration)
                XCTAssertEqual(reason, typed ? .memoryPressure : nil)
                var events: [GenerationEvent] = []
                for await event in stream { events.append(event) }
                XCTAssertEqual(events, [Self.chunk(index: 0, generationID: id), terminal])
                XCTAssertEqual(snapshot.terminalYielded, 1)
                XCTAssertEqual(snapshot.terminatedYields, 1)
                XCTAssertTrue(snapshot.accountingIsExact)
                XCTAssertEqual(attempted.withLock { $0 }, min(count, 3))
            }
        }
    }

    @concurrent func testPreviewDeliveryRetainsEveryChunkAcrossBothBounds() async throws {
        let id = UUID()
        let router = GenerationScopedEventRouter()
        let stream = router.stream(for: id, capacity: 1)
        router.beginGeneration(id)
        let preview = Metal4PreviewDelivery(capacity: 2) { @concurrent event, first in
            XCTAssertEqual(first, event == Self.chunk(index: 0, generationID: id))
            await router.yield(event, for: id)
        }
        let producer = Task { @concurrent in
            try await preview.run(ingress: GenerationCancellationIngress()) { @concurrent in
                try await Self.sendPreview(preview, count: 100, id: id, attempted: OSAllocatedUnfairLock(initialState: 0))
            }
            await router.yield(.completed(Self.result), for: id)
        }
        let consumer = Task { @concurrent in
            var events: [GenerationEvent] = []
            for await event in stream {
                events.append(event)
                await Task.yield()
            }
            return events
        }
        let timeout = Task { @concurrent in
            try await Task.sleep(for: .seconds(5))
            producer.cancel()
            consumer.cancel()
        }
        defer { timeout.cancel() }
        let events = await consumer.value
        try await producer.value
        let expected = (0 ..< 100).map { Self.chunk(index: $0, generationID: id) }
        XCTAssertEqual(events, expected + [.completed(Self.result)])
        XCTAssertTrue(router.snapshot(for: id).terminalDeliveryComplete)
    }

    private static func chunk(index: Int, generationID: UUID) -> GenerationEvent {
        .chunk(
            GenerationChunk(
                generationID: generationID,
                requestID: index,
                mode: "custom",
                title: "chunk",
                chunkPath: nil,
                isFinal: false,
                chunkDurationSeconds: nil,
                cumulativeDurationSeconds: nil,
                streamSessionDirectory: nil,
                chunkSequence: UInt64(index)
            )
        )
    }

    private static let result = GenerationResult(
        audioPath: "fixture.wav",
        durationSeconds: 1,
        streamSessionDirectory: nil,
        usedStreaming: true
    )
}
