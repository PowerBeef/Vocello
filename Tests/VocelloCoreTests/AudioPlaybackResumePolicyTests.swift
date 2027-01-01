import XCTest

final class AudioPlaybackResumePolicyTests: XCTestCase {
    func testExplicitPlayResumesHeardPositionRatherThanBufferedPreviewEnd() {
        // Physical regression: the complete 17.36-second preview was buffered;
        // the user paused at 15 seconds. Automatic completion returned false.
        let decision = AudioPlaybackResumePolicy.explicitPlay(currentTime: 15, duration: 17.36)
        XCTAssertEqual(decision.position, 15)
        XCTAssertTrue(decision.shouldPlay)
    }

    func testExplicitPlayAtOrBeyondEndRestartsWithoutASecondTap() {
        for position in [17.36, 18, 100] {
            let decision = AudioPlaybackResumePolicy.explicitPlay(currentTime: position, duration: 17.36)
            XCTAssertEqual(decision.position, 0)
            XCTAssertTrue(decision.shouldPlay)
        }
    }

    func testExplicitPlayPreservesNearEndPositionAndDoesNotApplyAutoplayThreshold() {
        let decision = AudioPlaybackResumePolicy.explicitPlay(currentTime: 17.30, duration: 17.36)
        XCTAssertEqual(decision.position, 17.30)
        XCTAssertTrue(decision.shouldPlay)
    }

    func testExplicitPlayClampsUnusablePositionWithoutFabricatingDuration() {
        let positions: [Double] = [-1, .nan, .infinity, -.infinity]
        for position in positions {
            let decision = AudioPlaybackResumePolicy.explicitPlay(currentTime: position, duration: 10)
            XCTAssertEqual(decision.position, 0)
            XCTAssertTrue(decision.shouldPlay)
        }
        let durations: [Double] = [0, -1, .nan, .infinity, -.infinity]
        for duration in durations {
            let decision = AudioPlaybackResumePolicy.explicitPlay(currentTime: 1, duration: duration)
            XCTAssertEqual(decision.position, 0)
            XCTAssertFalse(decision.shouldPlay)
        }
    }
}

final class GenerationPlaybackOwnershipTests: XCTestCase {
    func testInternalSegmentCleanupPreservesFinalPlaybackWithoutAcceptingLateChunks() {
        var owner = GenerationPlaybackOwnership()
        let operation = UUID(), stream = UUID()
        owner.begin(operation)
        XCTAssertTrue(owner.claimStream(stream, operationID: operation))
        owner.finishStream(operationID: operation)
        XCTAssertFalse(owner.acceptsChunk(stream))
        XCTAssertTrue(owner.owns(operation))
        owner.revoke()
        owner.finishStream(operationID: operation)
        XCTAssertFalse(owner.owns(operation))
    }

    func testDismissBeforeFirstChunkRejectsBothStreamAndCompletion() {
        var owner = GenerationPlaybackOwnership()
        let operation = UUID(), stream = UUID()
        owner.begin(operation)
        XCTAssertTrue(owner.claimStream(stream, operationID: operation))
        owner.revoke()
        XCTAssertFalse(owner.acceptsChunk(stream))
        XCTAssertFalse(owner.owns(operation))
    }

    func testSelectingLibraryAudioCannotBeUndoneByTheNextBatchLine() {
        var owner = GenerationPlaybackOwnership()
        let operation = UUID(), first = UUID(), next = UUID()
        owner.begin(operation)
        XCTAssertTrue(owner.claimStream(first, operationID: operation))
        owner.revoke()
        XCTAssertFalse(owner.claimStream(next, operationID: operation))
        XCTAssertFalse(owner.acceptsChunk(first))
        XCTAssertFalse(owner.acceptsChunk(next))
        XCTAssertFalse(owner.owns(operation))
    }

    func testLongFormSegmentsShareOwnershipButRejectOldChunks() {
        var owner = GenerationPlaybackOwnership()
        let operation = UUID(), first = UUID(), next = UUID()
        owner.begin(operation)
        XCTAssertTrue(owner.claimStream(first, operationID: operation))
        XCTAssertTrue(owner.acceptsChunk(first))
        XCTAssertTrue(owner.claimStream(next, operationID: operation))
        XCTAssertFalse(owner.acceptsChunk(first))
        XCTAssertTrue(owner.acceptsChunk(next))
        XCTAssertTrue(owner.owns(operation), "The joined output retains the same operation")
    }

    func testNewExplicitGenerationCanPlayWithoutReauthorizingOldResults() {
        var owner = GenerationPlaybackOwnership()
        let old = UUID(), new = UUID(), oldStream = UUID(), newStream = UUID()
        owner.begin(old)
        XCTAssertTrue(owner.claimStream(oldStream, operationID: old))
        owner.revoke()
        owner.begin(new)
        XCTAssertFalse(owner.acceptsChunk(oldStream))
        XCTAssertFalse(owner.claimStream(oldStream, operationID: old))
        XCTAssertFalse(owner.owns(old))
        XCTAssertTrue(owner.claimStream(newStream, operationID: new))
        XCTAssertTrue(owner.acceptsChunk(newStream))
        XCTAssertTrue(owner.owns(new))
    }

    func testUnregisteredChunksNeverTakeOverThePlayer() {
        var owner = GenerationPlaybackOwnership()
        XCTAssertFalse(owner.acceptsChunk(nil))
        XCTAssertFalse(owner.acceptsChunk(UUID()))
        owner.begin(UUID())
        XCTAssertFalse(owner.acceptsChunk(nil))
        XCTAssertFalse(owner.acceptsChunk(UUID()))
    }
}

final class PlaybackTransportPlacementTests: XCTestCase {
    func testActiveStudioTakeAlwaysHasExactlyOneInlineTransport() {
        for sidebar in [false, true] {
            XCTAssertEqual(PlaybackTransportPlacement.resolve(
                hasAudio: true, studioOwnsAudio: true, sidebarVisible: sidebar), .studio)
        }
    }

    func testLibraryOrDifferentStudioTakeFollowsSidebarVisibility() {
        XCTAssertEqual(PlaybackTransportPlacement.resolve(
            hasAudio: true, studioOwnsAudio: false, sidebarVisible: true), .sidebar)
        XCTAssertEqual(PlaybackTransportPlacement.resolve(
            hasAudio: true, studioOwnsAudio: false, sidebarVisible: false), .detail)
    }

    func testDismissedAudioLeavesNoGlobalTransport() {
        for sidebar in [false, true] {
            XCTAssertEqual(PlaybackTransportPlacement.resolve(
                hasAudio: false, studioOwnsAudio: false, sidebarVisible: sidebar), .none)
        }
    }
}

/// U04/U06: a user or system pause holds the live preview until Play; an
/// underrun does not. Each test drives the same start, completion and handoff
/// decisions the shared player makes, from the autoplay state it keeps.
final class LivePreviewAutoplayStateTests: XCTestCase {
    private let estimate = LivePreviewEstimate(text: String(repeating: "word ", count: 60))

    private func chunkStartsPlayback(
        _ state: LivePreviewAutoplayState, queued: TimeInterval
    ) -> LivePreviewStartPolicy.Decision {
        LivePreviewStartPolicy.decide(
            autoplayEnabled: state.allowsAutomaticPlayback,
            queuedChunks: 40,
            queuedDuration: queued,
            prebufferThreshold: 3,
            minimumBufferedDuration: 3.25,
            streamEnded: false,
            estimate: estimate
        )
    }

    func testUserPauseIsNotUndoneByLaterChunksOrTheFinalHandoff() {
        var state = LivePreviewAutoplayState()
        state.beginSession(operationID: nil, autoplayPreference: true)
        XCTAssertEqual(chunkStartsPlayback(state, queued: 12), .start)

        state.hold()
        for queued in [8.0, 12, 20, 40] {
            XCTAssertEqual(chunkStartsPlayback(state, queued: queued), .rejectAutoplay,
                           "a chunk past the prebuffer must not resume a paused preview")
        }
        XCTAssertEqual(LivePreviewStartPolicy.decide(
            autoplayEnabled: state.allowsAutomaticPlayback, queuedChunks: 40, queuedDuration: 12,
            prebufferThreshold: 3, minimumBufferedDuration: 3.25, streamEnded: true, estimate: estimate
        ), .rejectAutoplay, "a late chunk after completion must not hand off to the file either")
        XCTAssertEqual(LivePreviewCompletionPolicy.decide(
            previewStarted: true, queuedBuffers: 30, isPlaying: false,
            allowsAutomaticPlayback: state.allowsAutomaticPlayback, previewDisabled: false
        ), .awaitDrain, "completion leaves a held preview where the listener paused it")
        XCTAssertFalse(LivePreviewFinalHandoff.resolve(
            heardLivePreview: false, currentTime: 0, duration: 4,
            autoPlayEnabled: state.allowsAutomaticPlayback
        ).shouldAutoPlay, "a held take that never started does not autoplay its file")
    }

    func testUnderrunKeepsAutomaticResume() {
        var state = LivePreviewAutoplayState()
        state.beginSession(operationID: nil, autoplayPreference: true)
        // The underrun pauses the node directly; the state is untouched.
        XCTAssertTrue(state.allowsAutomaticPlayback)
        XCTAssertEqual(chunkStartsPlayback(state, queued: 1), .rejectBuffer)
        XCTAssertEqual(chunkStartsPlayback(state, queued: 12), .start)
    }

    func testExplicitPlayReleasesTheHold() {
        var state = LivePreviewAutoplayState()
        state.beginSession(operationID: nil, autoplayPreference: true)
        state.hold()
        state.play()
        XCTAssertTrue(state.allowsAutomaticPlayback)
        XCTAssertFalse(state.isHeld)
        XCTAssertEqual(chunkStartsPlayback(state, queued: 12), .start)
    }

    func testExplicitPlayWithAutoplayOffLetsUnderrunsResume() {
        var state = LivePreviewAutoplayState()
        state.beginSession(operationID: nil, autoplayPreference: false)
        XCTAssertFalse(state.allowsAutomaticPlayback)
        state.play()
        XCTAssertTrue(state.allowsAutomaticPlayback)
    }

    func testOperationHoldCarriesToItsNextTakeAndJoinedOutput() {
        let operation = UUID()
        var state = LivePreviewAutoplayState()
        state.beginSession(operationID: operation, autoplayPreference: true)
        state.hold()
        state.endSession()
        XCTAssertFalse(state.allowsAutomaticFinalPlayback(operationID: operation, autoplayPreference: true),
                       "the operation's joined output respects the hold after the session is gone")
        state.beginSession(operationID: operation, autoplayPreference: true)
        XCTAssertTrue(state.isHeld)
        XCTAssertFalse(state.allowsAutomaticPlayback, "the next segment or line does not start on its own")

        state.play()
        state.endSession()
        state.beginSession(operationID: operation, autoplayPreference: false)
        XCTAssertTrue(state.allowsAutomaticPlayback, "an explicit Play carries through the operation")
    }

    func testAnotherOperationOrLoneTakeStartsFromThePreference() {
        var state = LivePreviewAutoplayState()
        state.beginSession(operationID: UUID(), autoplayPreference: true)
        state.hold()
        state.endSession()
        state.beginSession(operationID: UUID(), autoplayPreference: true)
        XCTAssertTrue(state.allowsAutomaticPlayback)

        state.beginSession(operationID: nil, autoplayPreference: true)
        state.hold()
        state.endSession()
        XCTAssertFalse(state.isHeld, "a lone take's hold ends with it")
        state.beginSession(operationID: nil, autoplayPreference: true)
        XCTAssertTrue(state.allowsAutomaticPlayback)
        XCTAssertTrue(state.allowsAutomaticFinalPlayback(operationID: nil, autoplayPreference: true))
        XCTAssertFalse(state.allowsAutomaticFinalPlayback(operationID: nil, autoplayPreference: false))
    }

    func testOtherPlaybackBeforeTheFirstChunkHoldsTheSubmittedTake() {
        var state = LivePreviewAutoplayState()
        state.holdUpcomingSession()
        XCTAssertFalse(state.allowsAutomaticFinalPlayback(operationID: nil, autoplayPreference: true),
                       "a result that did not stream does not autoplay either")
        state.beginSession(operationID: nil, autoplayPreference: true)
        XCTAssertFalse(state.allowsAutomaticPlayback)
        XCTAssertFalse(state.holdsUpcomingSession)
        state.play()
        XCTAssertTrue(state.allowsAutomaticPlayback)

        var next = LivePreviewAutoplayState()
        next.holdUpcomingSession()
        next.clearUpcomingHold()
        next.beginSession(operationID: nil, autoplayPreference: true)
        XCTAssertTrue(next.allowsAutomaticPlayback, "a newly submitted take is not held by an earlier one")
    }

    func testPauseWhileTheLastTakePlaysHoldsTheTakeSubmittedAfterIt() {
        // S4: take A plays, take B is submitted (no session yet), the
        // listener pauses A; B's start tears A down, which ends A's own hold.
        var state = LivePreviewAutoplayState()
        state.beginSession(operationID: nil, autoplayPreference: true)
        state.hold()
        state.holdUpcomingSession()
        state.endSession()
        XCTAssertFalse(state.isHeld)
        state.beginSession(operationID: nil, autoplayPreference: true)
        XCTAssertFalse(state.allowsAutomaticPlayback, "B waits for Play")

        var resumed = LivePreviewAutoplayState()
        resumed.beginSession(operationID: nil, autoplayPreference: true)
        resumed.hold()
        resumed.holdUpcomingSession()
        resumed.play()
        XCTAssertFalse(resumed.holdsUpcomingSession, "Play on the shared player resumes the narration")
    }

    func testLoadingOtherAudioForgetsTheOperation() {
        let operation = UUID()
        var state = LivePreviewAutoplayState()
        state.beginSession(operationID: operation, autoplayPreference: true)
        state.hold()
        state.reset()
        XCTAssertNil(state.operationID)
        XCTAssertFalse(state.allowsAutomaticPlayback, "no session, nothing plays on its own")
        state.beginSession(operationID: operation, autoplayPreference: true)
        XCTAssertTrue(state.allowsAutomaticPlayback)
    }
}

/// U05: after an underrun, the tail generated before completion is played out
/// even when it is shorter than the prebuffer the resume waits for.
final class LivePreviewCompletionPolicyTests: XCTestCase {
    func testSubPrebufferTailAfterAnUnderrunPlaysOutAtCompletion() {
        // A ~4 s take: the preview started early, underran, and the remaining
        // ~2.9 s stays below the 3.25 s the resume needs.
        let estimate = LivePreviewEstimate(text: "one two three four five six seven eight nine ten")
        XCTAssertEqual(LivePreviewStartPolicy.decide(
            autoplayEnabled: true, queuedChunks: 9, queuedDuration: 2.9,
            prebufferThreshold: 3, minimumBufferedDuration: 3.25, streamEnded: false,
            underrunCount: 1, estimate: estimate
        ), .rejectBuffer, "the stall: no further chunk will arrive to fill the prebuffer")
        XCTAssertEqual(LivePreviewCompletionPolicy.decide(
            previewStarted: true, queuedBuffers: 9, isPlaying: false,
            allowsAutomaticPlayback: true, previewDisabled: false
        ), .playOutQueuedTail)
    }

    func testDrainedOrUnstartedPreviewHandsOffAtOnce() {
        XCTAssertEqual(LivePreviewCompletionPolicy.decide(
            previewStarted: false, queuedBuffers: 5, isPlaying: false,
            allowsAutomaticPlayback: true, previewDisabled: false
        ), .handOffNow)
        XCTAssertEqual(LivePreviewCompletionPolicy.decide(
            previewStarted: true, queuedBuffers: 0, isPlaying: false,
            allowsAutomaticPlayback: true, previewDisabled: false
        ), .handOffNow)
    }

    func testPlayingHeldOrDisabledPreviewWaitsForItsDrain() {
        XCTAssertEqual(LivePreviewCompletionPolicy.decide(
            previewStarted: true, queuedBuffers: 5, isPlaying: true,
            allowsAutomaticPlayback: true, previewDisabled: false
        ), .awaitDrain)
        XCTAssertEqual(LivePreviewCompletionPolicy.decide(
            previewStarted: true, queuedBuffers: 5, isPlaying: false,
            allowsAutomaticPlayback: false, previewDisabled: false
        ), .awaitDrain)
        XCTAssertEqual(LivePreviewCompletionPolicy.decide(
            previewStarted: true, queuedBuffers: 5, isPlaying: false,
            allowsAutomaticPlayback: true, previewDisabled: true
        ), .awaitDrain)
    }
}

final class LivePreviewStartPolicyTests: XCTestCase {
    func testEstimatePrebufferAndFinalFile() {
        let estimate = LivePreviewEstimate(text: String(repeating: "word ", count: 60))
        XCTAssertEqual(LivePreviewStartPolicy.decide(
            autoplayEnabled: true, queuedChunks: 1, queuedDuration: 3,
            prebufferThreshold: 3, minimumBufferedDuration: 3.25, streamEnded: false, estimate: estimate
        ), .rejectBuffer)
        XCTAssertEqual(LivePreviewStartPolicy.decide(
            autoplayEnabled: true, queuedChunks: 1, queuedDuration: 9,
            prebufferThreshold: 3, minimumBufferedDuration: 3.25, streamEnded: false, estimate: estimate
        ), .start)
        XCTAssertEqual(LivePreviewStartPolicy.decide(
            autoplayEnabled: true, queuedChunks: 0, queuedDuration: 0,
            prebufferThreshold: 3, minimumBufferedDuration: 3.25, streamEnded: true, estimate: estimate
        ), .start)
    }

    // MARK: - Pace-aware prebuffer (RF-48)

    private func pace(chunks: [(audio: TimeInterval, at: TimeInterval)]) -> LivePreviewPace {
        var pace = LivePreviewPace()
        for chunk in chunks { pace.record(chunkAudioSeconds: chunk.audio, at: chunk.at) }
        return pace
    }

    func testPaceIsAudioPerWallSecondAfterTheFirstChunk() {
        // The first chunk's audio and the wait before it are left out.
        let measured = pace(chunks: [(0.32, 10.0), (0.32, 10.1), (0.64, 10.3), (0.64, 10.5)])
        XCTAssertEqual(try XCTUnwrap(measured.audioSecondsPerSecond), 1.6 / 0.5, accuracy: 1e-9)

        XCTAssertNil(pace(chunks: [(0.32, 10.0)]).audioSecondsPerSecond, "one chunk is no pace")
        XCTAssertNil(
            pace(chunks: [(0.32, 10.0), (0.32, 10.2)]).audioSecondsPerSecond,
            "one interval is too few"
        )
        XCTAssertNil(
            pace(chunks: [(0.32, 10.0), (0.32, 10.05), (0.32, 10.1)]).audioSecondsPerSecond,
            "a burst shorter than the minimum span is no pace"
        )
        XCTAssertNil(
            pace(chunks: [(0.32, 10.0), (0.32, 10.4), (0.32, 10.2)]).audioSecondsPerSecond,
            "a clock that runs backwards makes the take unmeasurable"
        )
    }

    // MARK: - One rule for every speed

    private func supply(
        work: Double, trust: Double = 0.8, chunk: TimeInterval = 0.64,
        received: TimeInterval = 1.6, estimated: TimeInterval = 20
    ) throws -> LivePreviewSupply {
        try XCTUnwrap(LivePreviewSupply(
            pace: 1 / work, trust: trust, chunkSeconds: chunk,
            receivedSeconds: received, estimatedSeconds: estimated
        ))
    }

    func testTheStartBufferFollowsTheSpeedOfTheDevice() throws {
        // From a Mac at five times real time to a phone that needs 2.5 s for each second.
        let works = [0.2, 0.33, 0.41, 0.6, 0.8, 0.95, 1.1, 1.3, 1.45, 1.8, 2.5]
        let buffers = try works.map { try supply(work: $0).startBuffer() }
        XCTAssertEqual(buffers, buffers.sorted(), "a slower device never starts with less")
        XCTAssertEqual(buffers[0], LivePreviewSupply.shortestStartBuffer)
        XCTAssertLessThan(buffers[2], 0.7, "a recent iPhone starts from its second chunk")
        XCTAssertLessThan(buffers[4], 1.4)
        XCTAssertEqual(try XCTUnwrap(buffers.last), LivePreviewSupply.longestStartBuffer)

        // A short take on a slow device waits for what playback gains, not for the limit.
        XCTAssertLessThan(try supply(work: 1.45, estimated: 6).startBuffer(), 6)
        // Each pause adds to the cushion, up to three times.
        let steady = try supply(work: 0.8)
        XCTAssertEqual(steady.startBuffer(underruns: 1), steady.startBuffer() * 1.5, accuracy: 1e-9)
        XCTAssertEqual(steady.startBuffer(underruns: 9), steady.startBuffer() * 3, accuracy: 1e-9)
    }

    /// A take as long as its forecast that needs no more than the limit plays through on any device.
    func testATakeWithinItsForecastPlaysThrough() throws {
        for work in [0.2, 0.41, 0.8, 0.95, 1.1, 1.3, 1.45, 1.8, 2.5] {
            for (chunk, words) in [(0.32, 14), (0.64, 14), (0.64, 30)] {
                let estimate = try XCTUnwrap(LivePreviewEstimate(text: String(repeating: "word ", count: words)))
                var pace = LivePreviewPace()
                var received = 0.0
                var playedUntil: TimeInterval?
                var start = 0.0
                var arrival = 0.0
                while received < estimate.estimatedAudioDuration {
                    if received > 0 { arrival += chunk * work }
                    if let playedUntil {
                        XCTAssertLessThanOrEqual(
                            arrival, playedUntil, "work \(work), chunk \(chunk), at \(received) s"
                        )
                    }
                    pace.record(chunkAudioSeconds: chunk, at: arrival)
                    received += chunk
                    let decision = LivePreviewStartPolicy.decide(
                        autoplayEnabled: true, queuedChunks: 1, queuedDuration: received,
                        prebufferThreshold: 3, minimumBufferedDuration: 3.25, streamEnded: false,
                        estimate: estimate, supply: pace.supply(for: estimate)
                    )
                    if playedUntil == nil, decision == .start { start = arrival }
                    if playedUntil != nil || decision == .start { playedUntil = start + received }
                }
            }
        }
    }

    func testAnEarlierTakesPaceStandsInUntilTheOwnPaceIsKnown() throws {
        let estimate = try XCTUnwrap(LivePreviewEstimate(text: String(repeating: "word ", count: 40)))
        var pace = pace(chunks: [(0.32, 10.0), (0.32, 10.13)])
        XCTAssertNil(pace.supply(for: estimate), "a first take has no pace after two chunks")
        pace.recalledPace = 2.4
        XCTAssertEqual(try XCTUnwrap(pace.supply(for: estimate)).pace, 2.4)
        XCTAssertLessThanOrEqual(try XCTUnwrap(pace.supply(for: estimate)).startBuffer(), pace.receivedSeconds)

        pace.record(chunkAudioSeconds: 0.32, at: 10.6)
        pace.record(chunkAudioSeconds: 0.32, at: 11.0)
        XCTAssertEqual(try XCTUnwrap(pace.supply(for: estimate)).pace, 0.96, accuracy: 1e-9)
        XCTAssertEqual(pace.receivedSeconds, 1.28, accuracy: 1e-9)

        pace = LivePreviewPace()
        pace.recalledPace = 0
        XCTAssertNil(pace.supply(for: estimate), "no audio in no time is no pace")
    }

    func testOnlyAudioThatLastsToTheEndIsAllReleased() throws {
        // 20 s are still to come. At 1.45 playback gains 9 s on them.
        let slow = try supply(work: 1.45, received: 10, estimated: 30)
        XCTAssertFalse(slow.lasts(queuedSeconds: 9))
        XCTAssertTrue(slow.lasts(queuedSeconds: 10))
        XCTAssertTrue(try supply(work: 0.41).lasts(queuedSeconds: 0.32))
        // Past its forecast, a slow take is still taken to go on.
        XCTAssertFalse(try supply(work: 1.45, received: 40, estimated: 30).lasts(queuedSeconds: 2))
        XCTAssertGreaterThan(slow.leadSeconds, 0.64 * 1.45, "longer than the wait for a chunk")
    }

    // MARK: - Pauses of the speech

    private func speech(_ parts: (loud: Bool, seconds: Double)...) -> [Int16] {
        parts.flatMap { part in
            (0..<Int((part.seconds * 24_000).rounded())).map { part.loud ? ($0 % 40 < 20 ? 6_000 : -6_000) : Int16($0 % 7) }
        }
    }

    func testAPauseOfTheSpeechIsFoundInItsMiddle() {
        var finder = LivePreviewPauseFinder()
        let samples = speech((true, 0.2), (false, 0.14), (true, 0.3))
        XCTAssertEqual(finder.lastPause(in: samples, sampleRate: 24_000), Int((0.34 - 0.06) * 24_000))

        finder = LivePreviewPauseFinder()
        XCTAssertNil(finder.lastPause(in: speech((true, 0.2), (false, 0.1), (true, 0.34)), sampleRate: 24_000),
                     "a short closure inside a word is no pause")
        finder = LivePreviewPauseFinder()
        let two = speech((false, 0.2), (true, 0.2), (false, 0.12), (true, 0.12))
        XCTAssertEqual(finder.lastPause(in: two, sampleRate: 24_000), Int(0.46 * 24_000), "the latest one counts")
        XCTAssertNil(finder.lastPause(in: [Int16](), sampleRate: 24_000))
        XCTAssertNil(finder.lastPause(in: samples, sampleRate: 0))
    }

    func testAPauseMayBeginInTheChunkBefore() {
        var finder = LivePreviewPauseFinder()
        XCTAssertNil(finder.lastPause(in: speech((true, 0.24), (false, 0.08)), sampleRate: 24_000))
        XCTAssertEqual(
            finder.lastPause(in: speech((false, 0.04), (true, 0.28)), sampleRate: 24_000), 0,
            "its middle lies in the chunk before, so nothing of this chunk goes with it"
        )
        XCTAssertNil(finder.lastPause(in: speech((true, 0.32)), sampleRate: 24_000))
    }

    func testAdaptiveFallbackGrowsWithUnderruns() {
        XCTAssertEqual(LivePreviewStartPolicy.decide(
            autoplayEnabled: true, queuedChunks: 3, queuedDuration: 3.25,
            prebufferThreshold: 3, minimumBufferedDuration: 3.25, streamEnded: false
        ), .start)
        XCTAssertEqual(LivePreviewStartPolicy.decide(
            autoplayEnabled: true, queuedChunks: 5, queuedDuration: 6,
            prebufferThreshold: 3, minimumBufferedDuration: 3.25, streamEnded: false, underrunCount: 1
        ), .rejectBuffer)
        XCTAssertEqual(LivePreviewStartPolicy.decide(
            autoplayEnabled: true, queuedChunks: 6, queuedDuration: 5.6875,
            prebufferThreshold: 3, minimumBufferedDuration: 3.25, streamEnded: false, underrunCount: 1
        ), .start)
    }
}

final class LivePreviewFinalHandoffTests: XCTestCase {
    func testUnheardPreviewStartsTheFileFromZeroWhenAllowed() {
        XCTAssertEqual(
            LivePreviewFinalHandoff.resolve(heardLivePreview: false, currentTime: 2, duration: 4, autoPlayEnabled: true),
            LivePreviewFinalHandoff(preserveCurrentTime: 0, shouldAutoPlay: true)
        )
    }

    func testFullyHeardPreviewLoadsTheFileWithoutReplaying() {
        XCTAssertEqual(
            LivePreviewFinalHandoff.resolve(
                heardLivePreview: true, currentTime: 3, previewDuration: 10, duration: 10, autoPlayEnabled: true
            ),
            LivePreviewFinalHandoff(preserveCurrentTime: 0, shouldAutoPlay: false, restsAtEnd: true)
        )
    }

    func testHeldPreviewKeepsItsPositionWithoutPlaying() {
        // S3: a held take's file loads where the listener stopped.
        XCTAssertEqual(
            LivePreviewFinalHandoff.resolve(
                heardLivePreview: true, currentTime: 4, previewDuration: 4, duration: 10, autoPlayEnabled: false
            ),
            LivePreviewFinalHandoff(preserveCurrentTime: 4, shouldAutoPlay: false)
        )
        XCTAssertEqual(
            LivePreviewFinalHandoff.resolve(
                heardLivePreview: true, currentTime: 9.95, previewDuration: 9.95, duration: 10, autoPlayEnabled: false
            ),
            LivePreviewFinalHandoff(preserveCurrentTime: 0, shouldAutoPlay: false, restsAtEnd: true),
            "a take held at its end starts over on Play"
        )
    }

    func testInterruptedPreviewContinuesAtTheHeardPosition() {
        XCTAssertEqual(
            LivePreviewFinalHandoff.resolve(
                heardLivePreview: true, currentTime: 4, previewDuration: 4, duration: 10, autoPlayEnabled: true
            ),
            LivePreviewFinalHandoff(preserveCurrentTime: 4, shouldAutoPlay: true)
        )
    }
}

/// The bar between the forecast length of a preview and the real one.
final class PlaybackProgressGlideTests: XCTestCase {
    /// Every 10 ms from the moment the real length is known to the end.
    private func bar(from shown: Double, at time: TimeInterval, duration: TimeInterval) -> [Double] {
        let glide = PlaybackProgressGlide(from: shown, at: time, duration: duration)
        return stride(from: time, through: duration, by: 0.01).map { now in
            now / duration + (glide?.offset(at: now) ?? 0)
        }
    }

    func testTheBarNeverJumpsStopsOrStepsBack() throws {
        // Forecast too short, too long, far too short near the end, and right.
        for (shown, time, duration) in [(0.5, 5.0, 14.0), (0.25, 5.0, 14.0), (0.9, 9.0, 12.0), (0.05, 1.0, 20.0)] {
            let positions = bar(from: shown, at: time, duration: duration)
            XCTAssertEqual(try XCTUnwrap(positions.first), shown, accuracy: 1e-9, "the bar stays where it was")
            XCTAssertEqual(try XCTUnwrap(positions.last), 1, accuracy: 2e-3, "and ends with the audio")
            let normal = 0.01 / duration
            for (earlier, later) in zip(positions, positions.dropFirst()) {
                XCTAssertGreaterThan(later, earlier, "\(shown) of \(duration) s")
                XCTAssertLessThanOrEqual(later - earlier, normal * 1.5 + 1e-9, "\(shown) of \(duration) s")
            }
        }
    }

    func testTheBarReachesItsTruePlaceLongBeforeTheEnd() throws {
        // 0.5 shown, 5/14 true: 0.143 of 14 s closes at half speed in 4 s.
        let glide = try XCTUnwrap(PlaybackProgressGlide(from: 0.5, at: 5, duration: 14))
        XCTAssertTrue(glide.covers(8.9))
        XCTAssertFalse(glide.covers(9.1))
        XCTAssertEqual(glide.offset(at: 9.1), 0)
        XCTAssertFalse(glide.covers(4.9), "a position before the change is exact")
    }

    func testNothingGlidesWithoutADifferenceOrWithoutAudioLeft() {
        XCTAssertNil(PlaybackProgressGlide(from: 0, at: 0, duration: 10))
        XCTAssertNil(PlaybackProgressGlide(from: 0.5, at: 5, duration: 10))
        XCTAssertNil(PlaybackProgressGlide(from: 0.8, at: 10, duration: 10))
        XCTAssertNil(PlaybackProgressGlide(from: 0.8, at: 10, duration: 0))
    }
}

/// U07: within one operation the next take waits for the take still playing.
final class LivePreviewSuccessionPolicyTests: XCTestCase {
    func testNextTakeOfTheOperationWaitsForTheTakeThatPlays() {
        let operation = UUID()
        XCTAssertEqual(LivePreviewSuccessionPolicy.decide(
            incomingOperationID: operation, previousOperationID: operation, previous: .playing
        ), .queue)
        XCTAssertEqual(LivePreviewSuccessionPolicy.decide(
            incomingOperationID: operation, previousOperationID: operation, previous: .unplayedTail
        ), .releaseTailThenQueue, "a segment's sub-prebuffer tail plays before the next segment")
    }

    func testPauseHoldsTheWholeNarration() {
        let operation = UUID()
        XCTAssertEqual(LivePreviewSuccessionPolicy.decide(
            incomingOperationID: operation, previousOperationID: operation, previous: .held
        ), .queue, "S5: the next take waits behind a held take; Play resumes it, then the queue")
    }

    func testSilentPreviousTakeGivesWayAtOnce() {
        let operation = UUID()
        XCTAssertEqual(LivePreviewSuccessionPolicy.decide(
            incomingOperationID: operation, previousOperationID: operation, previous: .silent
        ), .startNow)
    }

    func testAnotherOperationOrALoneTakeReplacesWhatPlays() {
        XCTAssertEqual(LivePreviewSuccessionPolicy.decide(
            incomingOperationID: UUID(), previousOperationID: UUID(), previous: .playing
        ), .startNow)
        XCTAssertEqual(LivePreviewSuccessionPolicy.decide(
            incomingOperationID: nil, previousOperationID: nil, previous: .held
        ), .startNow)
        XCTAssertEqual(LivePreviewSuccessionPolicy.decide(
            incomingOperationID: UUID(), previousOperationID: nil, previous: .playing
        ), .startNow)
    }
}

/// S2: a promoted take whose stream has ended plays what it has.
final class LivePreviewPromotionPolicyTests: XCTestCase {
    func testShortSegmentWithASuccessorPlaysWithoutItsPrebuffer() {
        XCTAssertEqual(LivePreviewPromotionPolicy.decide(
            streamEnded: true, queuedBuffers: 4, isPlaying: false, allowsAutomaticPlayback: true
        ), .play)
    }

    func testEndedTakeWithNothingQueuedGivesWayToTheNext() {
        XCTAssertEqual(LivePreviewPromotionPolicy.decide(
            streamEnded: true, queuedBuffers: 0, isPlaying: false, allowsAutomaticPlayback: true
        ), .skipToNext)
    }

    func testStreamingPlayingOrHeldTakeWaits() {
        XCTAssertEqual(LivePreviewPromotionPolicy.decide(
            streamEnded: false, queuedBuffers: 4, isPlaying: false, allowsAutomaticPlayback: true
        ), .wait, "a take still streaming fills its prebuffer as usual")
        XCTAssertEqual(LivePreviewPromotionPolicy.decide(
            streamEnded: true, queuedBuffers: 4, isPlaying: true, allowsAutomaticPlayback: true
        ), .wait)
        XCTAssertEqual(LivePreviewPromotionPolicy.decide(
            streamEnded: true, queuedBuffers: 4, isPlaying: false, allowsAutomaticPlayback: false
        ), .wait)
    }
}

/// S6, N1, N2: the waiting takes' order and bookkeeping.
final class LivePreviewTakeQueueTests: XCTestCase {
    private typealias Queue = LivePreviewTakeQueue<Int, String, String>

    private func admit(
        _ queue: inout Queue,
        sessionID: String?,
        operationID: UUID? = nil,
        pending: inout LivePreviewEstimate?,
        currentBacklog: TimeInterval = 0
    ) {
        queue.admit(
            sessionID: sessionID,
            operationID: operationID,
            details: sessionID ?? "unnamed",
            sessionDirectory: nil,
            pendingEstimate: &pending,
            fallbackEstimate: LivePreviewEstimate(text: "fallback"),
            currentBacklogSeconds: currentBacklog
        )
    }

    @discardableResult
    private func route(
        _ queue: inout Queue,
        _ chunk: Int,
        to sessionID: String,
        isCurrent: Bool = false,
        cumulative: TimeInterval? = nil,
        seconds: TimeInterval = 1,
        receivedAt: TimeInterval = 0,
        currentBacklog: TimeInterval = 0
    ) -> Queue.Routing {
        queue.route(
            chunk,
            sessionID: sessionID,
            isCurrentSession: isCurrent,
            sessionDirectory: nil,
            chunkSeconds: seconds,
            cumulativeDuration: cumulative,
            receivedAt: receivedAt,
            currentBacklogSeconds: currentBacklog
        )
    }

    func testAWaitingTakeIsTimedWhenItsChunksArrive() {
        var queue = Queue()
        var pending: LivePreviewEstimate?
        admit(&queue, sessionID: "line-2", pending: &pending)
        for (index, at) in [20.0, 20.5, 21.0, 21.5].enumerated() {
            route(&queue, index, to: "line-2", cumulative: Double(index + 1) * 0.64, receivedAt: at)
        }
        let pace = queue.popFirst()?.pace
        XCTAssertEqual(try XCTUnwrap(pace?.audioSecondsPerSecond), 1.28, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(pace?.receivedSeconds), 2.56, accuracy: 1e-9)
    }

    func testAWaitingTakeRemembersThatItsStreamHasEnded() {
        var queue = Queue()
        var pending: LivePreviewEstimate?
        XCTAssertFalse(queue.endStream(sessionID: "a"), "no waiting take owns it")
        admit(&queue, sessionID: "a", pending: &pending)
        admit(&queue, sessionID: "b", pending: &pending)
        XCTAssertTrue(queue.endStream(sessionID: "a"))
        XCTAssertEqual(queue.takes.map(\.streamEnded), [true, false])
    }

    func testAdmissionConsumesThePendingEstimate() {
        var queue = Queue()
        let submitted = LivePreviewEstimate(text: String(repeating: "word ", count: 20))
        var pending = submitted
        admit(&queue, sessionID: "line-2", pending: &pending)
        XCTAssertNil(pending, "the next submission sets the estimate of the take after it")
        XCTAssertEqual(queue.takes.first?.estimate, submitted)
        admit(&queue, sessionID: "line-3", pending: &pending)
        XCTAssertEqual(queue.takes.last?.estimate, LivePreviewEstimate(text: "fallback"))
    }

    func testChunksFollowTheirStreamAndAnUnnamedTakeAdoptsANewStream() {
        var queue = Queue()
        var pending: LivePreviewEstimate?
        admit(&queue, sessionID: "segment-2", pending: &pending)
        admit(&queue, sessionID: nil, pending: &pending)
        XCTAssertEqual(route(&queue, 1, to: "segment-2"), .stored(firstAudio: true))
        XCTAssertEqual(route(&queue, 2, to: "segment-2"), .stored(firstAudio: false))
        XCTAssertEqual(route(&queue, 9, to: "current", isCurrent: true), .notQueued,
                       "the playing take's own chunk is not adopted")
        XCTAssertEqual(route(&queue, 3, to: "segment-3"), .stored(firstAudio: true))
        XCTAssertEqual(queue.takes.map(\.sessionID), ["segment-2", "segment-3"])
        XCTAssertEqual(queue.takes.map(\.chunks), [[1, 2], [3]])
        XCTAssertEqual(route(&queue, 4, to: "segment-4"), .notQueued, "no waiting take is unnamed any more")
    }

    func testResultsBelongToTheNewestTakeInOrder() {
        var queue = Queue()
        XCTAssertFalse(queue.attach("orphan", details: "none"), "with no waiting take the player applies it")
        var pending: LivePreviewEstimate?
        let operation = UUID()
        admit(&queue, sessionID: "line-2", operationID: operation, pending: &pending)
        XCTAssertTrue(queue.attach("result-2", details: "line-2"))
        XCTAssertTrue(queue.attach("result-3", details: "line-3"))
        XCTAssertEqual(queue.takes.map(\.completion), ["result-2", "result-3"])
        let streamedNothing = queue.takes.last
        XCTAssertNil(streamedNothing?.sessionID)
        XCTAssertEqual(streamedNothing?.operationID, operation)
        XCTAssertEqual(streamedNothing?.acceptsUnnamedChunks, false, "a completed take adopts no stream")
        XCTAssertEqual(route(&queue, 1, to: "line-4"), .notQueued)
    }

    func testBacklogCountsCumulativeAudio() {
        var queue = Queue()
        var pending: LivePreviewEstimate?
        admit(&queue, sessionID: "a", pending: &pending)
        route(&queue, 1, to: "a", cumulative: 0.32)
        route(&queue, 2, to: "a", cumulative: 0.64)
        admit(&queue, sessionID: "b", pending: &pending)
        route(&queue, 3, to: "b", cumulative: nil, seconds: 0.5)
        XCTAssertEqual(queue.backlogSeconds, 1.14, accuracy: 1e-9)
    }

    func testPastTheBoundTheNewcomerKeepsItsResultButNotItsPreview() {
        let bound = Queue.maximumBacklogSeconds
        var queue = Queue()
        var pending: LivePreviewEstimate?
        admit(&queue, sessionID: "a", pending: &pending, currentBacklog: 10)
        XCTAssertEqual(route(&queue, 1, to: "a", seconds: bound - 20, currentBacklog: 10), .stored(firstAudio: true))
        XCTAssertEqual(route(&queue, 2, to: "a", seconds: 20, currentBacklog: 10), .dropped,
                       "N1: the bound holds on every chunk, not only at admission")
        XCTAssertTrue(queue.takes[0].isPreviewTruncated)
        XCTAssertEqual(route(&queue, 3, to: "a", seconds: 0.1, currentBacklog: 0), .dropped,
                       "a truncated preview stays truncated")

        admit(&queue, sessionID: "b", pending: &pending, currentBacklog: 30)
        XCTAssertTrue(queue.takes[1].isPreviewTruncated, "N2: the newcomer gives up its preview")
        XCTAssertEqual(route(&queue, 4, to: "b"), .dropped)
        XCTAssertTrue(queue.attach("result-b", details: "b"), "its result still waits for its turn")
        XCTAssertEqual(queue.takes[1].completion, "result-b")
        XCTAssertEqual(queue.takes.map(\.chunks), [[1], []])
    }

    func testOrderAndRemovalOfAnotherOperationsTakes() {
        var queue = Queue()
        var pending: LivePreviewEstimate?
        let old = UUID(), current = UUID()
        admit(&queue, sessionID: "old", operationID: old, pending: &pending)
        admit(&queue, sessionID: "kept", operationID: current, pending: &pending)
        let removed = queue.removeAll { $0.operationID == old }
        XCTAssertEqual(removed.map(\.sessionID), ["old"])
        XCTAssertEqual(queue.popFirst()?.sessionID, "kept")
        XCTAssertNil(queue.popFirst())
        XCTAssertTrue(queue.isEmpty)
    }
}

/// U08: a completed card mirrors the shared player only while it holds the card's file.
final class SharedPlayerAdoptionTests: XCTestCase {
    func testCardForAnotherTakeIsIdleAtItsStart() {
        let adoption = SharedPlayerAdoption.resolve(
            cardFilePath: "/outputs/take-a.wav", sharedFilePath: "/outputs/take-b.wav",
            sharedIsPlaying: true, sharedCurrentTime: 7.5, sharedDuration: 12
        )
        XCTAssertFalse(adoption.mirrorsSharedPlayer)
        XCTAssertFalse(adoption.isPlaying)
        XCTAssertEqual(adoption.currentTime, 0)
        XCTAssertNil(adoption.duration, "the length comes from the card's own file")

        let cleared = SharedPlayerAdoption.resolve(
            cardFilePath: "/outputs/take-a.wav", sharedFilePath: nil,
            sharedIsPlaying: false, sharedCurrentTime: 3, sharedDuration: 9
        )
        XCTAssertFalse(cleared.mirrorsSharedPlayer)
        XCTAssertEqual(cleared.currentTime, 0)
    }

    func testCardForTheSharedTakeMirrorsIt() {
        let adoption = SharedPlayerAdoption.resolve(
            cardFilePath: "/outputs/take-a.wav", sharedFilePath: "/outputs/take-a.wav",
            sharedIsPlaying: true, sharedCurrentTime: 2.25, sharedDuration: 6
        )
        XCTAssertEqual(adoption, SharedPlayerAdoption(
            mirrorsSharedPlayer: true, isPlaying: true, currentTime: 2.25, duration: 6
        ))
        XCTAssertNil(SharedPlayerAdoption.resolve(
            cardFilePath: "/outputs/take-a.wav", sharedFilePath: "/outputs/take-a.wav",
            sharedIsPlaying: false, sharedCurrentTime: 0, sharedDuration: 0
        ).duration)
    }
}

/// P08-07: Chinese, Japanese and Korean are timed per character; other text is unchanged.
final class LivePreviewEstimateTests: XCTestCase {
    private func estimate(_ text: String) throws -> TimeInterval {
        try XCTUnwrap(LivePreviewEstimate(text: text)).estimatedAudioDuration
    }

    func testAlphabeticEstimateIsUnchanged() throws {
        // 6 words at 2.45/s beat 26 characters at 16/s, plus two pauses.
        XCTAssertEqual(try estimate("Hello there, how are you today?"), 6 / 2.45 + 2 * 0.08, accuracy: 1e-9)
        XCTAssertEqual(try estimate("Hi"), 0.8, accuracy: 1e-9)
        XCTAssertNil(LivePreviewEstimate(text: "   "))
    }

    func testChineseIsTimedPerCharacter() throws {
        XCTAssertEqual(try estimate(String(repeating: "天", count: 50)), 13, accuracy: 1e-9)
        // 12 Han characters and two full-width stops (pauses, and 16/s characters).
        XCTAssertEqual(try estimate("今天天气很好。我们去公园吧。"), 12 * 0.26 + 2.0 / 16 + 2 * 0.08, accuracy: 1e-9)
        let prebuffer = try XCTUnwrap(LivePreviewEstimate(text: String(repeating: "天", count: 50)))
            .requiredBufferDuration(minimumBufferedDuration: 3.25)
        XCTAssertEqual(prebuffer, 13 * 0.35, accuracy: 1e-9, "a 50-character script buffers 35 % of ~13 s")
    }

    func testJapaneseAndKoreanAreTimedPerCharacter() throws {
        // Five kana and two Han read as Japanese, one ideographic comma.
        XCTAssertEqual(try estimate("こんにちは、世界"), 7 * 0.22 + 1.0 / 16 + 0.08, accuracy: 1e-9)
        XCTAssertEqual(try estimate("안녕하세요 반갑습니다"), 10 * 0.22, accuracy: 1e-9)
    }

    func testMixedScriptAddsBothParts() throws {
        XCTAssertEqual(try estimate("第3章"), 2 * 0.26 + 1 / 2.45, accuracy: 1e-9)
    }

    // MARK: - The live preview's playhead (RF-61, audit finding A3)

    func testThePlayheadIsTheNodeClockUntilAnUnderrun() {
        var playhead = LivePreviewPlayhead()
        playhead.bufferPlayed(seconds: 1)
        // A user pause and resume change nothing: the node's clock continues by itself.
        XCTAssertEqual(playhead.heardSeconds(nodeSeconds: 3), 3)
        XCTAssertEqual(playhead.offset, 0)
    }

    func testAnUnderrunAnchorsThePlayheadToWhatWasPlayed() {
        var playhead = LivePreviewPlayhead()
        playhead.bufferPlayed(seconds: 1.2)
        playhead.bufferPlayed(seconds: 0.8)
        let silence = 1024.0 / 24_000.0
        // The node was held 80 ms after its last buffer ended.
        playhead.underrun(nodeSeconds: 2.08, leadingSilenceSeconds: silence)
        XCTAssertEqual(playhead.heardSeconds(nodeSeconds: 2.08), 2.0, accuracy: 1e-9)
        XCTAssertEqual(playhead.heardSeconds(nodeSeconds: 2.08 + silence), 2.0, accuracy: 1e-9)
        XCTAssertEqual(playhead.heardSeconds(nodeSeconds: 2.08 + silence + 0.5), 2.5, accuracy: 1e-9)

        // A second underrun anchors again, from the audio played by then.
        playhead.bufferPlayed(seconds: 1)
        playhead.underrun(nodeSeconds: 2.08 + silence + 1.03, leadingSilenceSeconds: silence)
        XCTAssertEqual(
            playhead.heardSeconds(nodeSeconds: 2.08 + silence + 1.03 + silence + 0.25), 3.25, accuracy: 1e-9
        )
    }

    func testAnUnderrunWithoutAClockOrWithUnusableValuesNeverMovesThePlayheadBack() {
        var playhead = LivePreviewPlayhead()
        playhead.bufferPlayed(seconds: 2)
        playhead.bufferPlayed(seconds: .nan)
        playhead.bufferPlayed(seconds: -1)
        XCTAssertEqual(playhead.playedSeconds, 2)
        playhead.underrun(nodeSeconds: nil, leadingSilenceSeconds: 0.04)
        XCTAssertEqual(playhead.heardSeconds(nodeSeconds: 2.0), 2.0, accuracy: 1e-9)
        XCTAssertEqual(playhead.heardSeconds(nodeSeconds: 2.54), 2.5, accuracy: 1e-9)
        XCTAssertEqual(playhead.heardSeconds(nodeSeconds: .nan), 2.0)
        playhead.underrun(nodeSeconds: .infinity, leadingSilenceSeconds: .nan)
        XCTAssertEqual(playhead.heardSeconds(nodeSeconds: 0), 2.0)
    }
}
