#if QVOICE_DEVICE_DIAGNOSTICS
import AVFoundation
import CryptoKit
import Foundation
import OSLog
import QwenVoiceCore
import Speech
import UIKit
import VocelloQwen3Core

/// Headless, non-UI on-device diagnostics runner — the iOS analog of `vocello bench`.
///
/// Fires **only** when one of its purpose-specific diagnostics environment variables is present
/// and non-empty, so it ships completely inert (a normal user launch never sets one).
/// `scripts/ios_device.sh bench` sets the generation spec — together with `QWENVOICE_DEBUG=1` (lights
/// up `TelemetryGate`, so the engine appends its decode/RTF/audioQC row to
/// `diagnostics/engine/generations.jsonl`) and `QVOICE_IOS_DEVICE_RUN_ID=<runID>`
/// (tags the run) — launches the app over `devicectl`, polls for the completion
/// sentinel, then pulls the run from the app's Caches mirror and runs the summarizer.
///
/// Spec format (the env value): `<mode>:<variant>:<text>`, e.g.
/// `custom:speed:Hello from Vocello on device`. `mode ∈ custom|design|clone`,
/// `variant ∈ speed|quality` (iPhone resolves speed-only regardless), and the text is
/// everything after the second `:` (so it may itself contain colons). Forgiving:
/// a bare `1`/`on`/`true`/`yes`, a bare mode, or a partial spec all fall back to
/// sensible defaults.
///
/// Optional companion env `QVOICE_IOS_DEVICE_DIAGNOSTICS_LANGUAGE` sets the UI language picker
/// equivalent (`english`, `french`, `auto`, …) on the generation request. Omitted
/// behaves like Auto. `scripts/ios_device.sh lang-bench` sets it per matrix cell.
/// `QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED=<UInt64>` pins the request's sampling stream for
/// predeclared diagnostic cohorts; an invalid value fails before generation.
/// `QVOICE_IOS_DEVICE_DIAGNOSTICS_VARIATION` may only name `expressive`: every take samples
/// as Expressive since RF-58, and any other value fails before generation.
///
/// Clone diagnostics additionally require `QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID`
/// to identify the exact prepared voice. They never select an arbitrary saved voice or
/// substitute a bundled speaker preview.
///
/// When `QVOICE_IOS_DEVICE_DIAGNOSTICS_VERIFY_OUTPUT=1`, after a successful generation the runner
/// transcribes the output WAV in-process (Speech) and stamps `outputVerification`
/// on the diagnostics sentinel for `scripts/check_language_output.py`. The completed
/// run also mirrors only its exact WAV as `output.wav`, with bounded sample metadata
/// and a SHA-256 digest in the sentinel; raw prompts and absolute paths are omitted.
///
/// The runner drives the same in-process `TTSEngineStore.generate(_:)` the UI uses —
/// no UI interaction — then writes `diagnostics/<runID>/device-diagnostics-done.json`. It never
/// calls `exit()`; the app stays up so the script can pull the diagnostics container.
@MainActor
enum IOSDeviceDiagnosticsRunner {
    private static let logger = Logger(
        subsystem: "com.patricedery.vocello",
        category: "device-diagnostics"
    )
    private static let environmentKey = "QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC"
    /// PA-17: the store refuses clone generation and enrollment until the phone's
    /// visible Settings consent is recorded; every headless lane names that one
    /// precondition with this reason (`scripts/ios_device.sh` turns it into advice).
    private static let cloneConsentNotRecordedReason = "clone-consent-not-recorded"
    private static let memoryQualificationEnvironmentKey =
        "QVOICE_IOS_DEVICE_MEMORY_QUALIFICATION_SPEC"
    private static let cloneConditioningAcceptanceEnvironmentKey =
        "QVOICE_IOS_DEVICE_CLONE_CONDITIONING_ACCEPTANCE"
    private static let voiceReliabilityTranscriptionEnvironmentKey =
        "QVOICE_IOS_DEVICE_VOICE_RELIABILITY_TRANSCRIPTION_SPEC"
    private static let voiceReliabilityExportEnvironmentKey =
        "QVOICE_IOS_DEVICE_VOICE_RELIABILITY_EXPORT_SPEC"
    private static let voiceReliabilityExportCleanupEnvironmentKey =
        "QVOICE_IOS_DEVICE_VOICE_RELIABILITY_EXPORT_CLEANUP_RUN_ID"
    private static let voiceReliabilityCodecTraceEnvironmentKey =
        "QVOICE_IOS_DEVICE_VOICE_RELIABILITY_CAPTURE_CODEC_TRACE"
    private static let expectedCloneAudioSHA256EnvironmentKey =
        "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256"
    private static let expectedCloneTranscriptSHA256EnvironmentKey =
        "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256"
    private static let speechAssetLocalesEnvironmentKey =
        "QVOICE_IOS_SPEECH_ASSET_LOCALES"
    private static let enrollVoiceNameEnvironmentKey =
        "QVOICE_IOS_DEVICE_ENROLL_VOICE_NAME"
    private static let runIDKey = "QVOICE_IOS_DEVICE_RUN_ID"
    private static let languageEnvKey = "QVOICE_IOS_DEVICE_DIAGNOSTICS_LANGUAGE"
    private static let verifyOutputEnvKey = "QVOICE_IOS_DEVICE_DIAGNOSTICS_VERIFY_OUTPUT"
    private static let cloneVoiceIDEnvKey = "QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID"
    private static let seedEnvKey = "QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED"
    private static let variationEnvKey = "QVOICE_IOS_DEVICE_DIAGNOSTICS_VARIATION"
    private static let warmTakesEnvKey = "QVOICE_IOS_DEVICE_DIAGNOSTICS_WARM_TAKES"
    private static let customSpeakerEnvKey = "QVOICE_IOS_DEVICE_DIAGNOSTICS_CUSTOM_SPEAKER"
    private static let designInstructionEnvKey = "QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_INSTRUCTION"
    private static let designDeliveryEnvKey =
        "QVOICE_IOS_DEVICE_DIAGNOSTICS_DESIGN_DELIVERY"

    /// Default benchmark sentence — long enough to exercise streaming chunking,
    /// free of any personal/sensitive content.
    private static let defaultText =
        "Vocello on-device diagnostics check. The quick brown fox jumps over the lazy dog, "
        + "then pauses, takes a breath, and reads one more sentence aloud."
    /// Default Voice Design brief when a `design` run supplies only text.
    private static let defaultVoiceBrief =
        "A warm, friendly narrator with a calm, measured pace."

    struct Spec {
        var mode: GenerationMode
        var variant: ModelVariantKind
        var text: String
    }

    /// True when the launch environment requested a diagnostic generation.
    /// Request detection compiles only into device-diagnostics builds
    /// (`scripts/ios_device.sh`), matching the knob registry's
    /// `device-diagnostics-harness` group; a distribution build never reads these keys.
    static var isRequested: Bool {
        #if QVOICE_DEVICE_DIAGNOSTICS
        if IOSStartupReliabilityRunner.isRequested { return true }
        let keys = [
            environmentKey,
            memoryQualificationEnvironmentKey,
            speechAssetLocalesEnvironmentKey,
            enrollVoiceNameEnvironmentKey,
            cloneConditioningAcceptanceEnvironmentKey,
            voiceReliabilityTranscriptionEnvironmentKey,
            voiceReliabilityExportEnvironmentKey,
            voiceReliabilityExportCleanupEnvironmentKey,
        ]
        return keys.contains { key in
            guard let raw = ProcessInfo.processInfo.environment[key]?
                .trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !raw.isEmpty
        }
        #else
        false
        #endif
    }

    /// Kick off the diagnostic generation if requested. Safe to call once after engine init;
    /// no-op when `QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC` is unset. Runs detached on the MainActor so it
    /// doesn't block app startup.
    static func runIfRequested(engine: TTSEngineStore) {
        guard isRequested else { return }
        if IOSStartupReliabilityRunner.runIfRequested(engine: engine) {
            IOSInterruptionRecorder.shared.start()
            return
        }
        #if QVOICE_DEVICE_DIAGNOSTICS
        // Crash-capture lane verification: deliberately fault so MetricKit captures the
        // crash and the `scripts/ios_device.sh crashes --test` flow can symbolicate it
        // against the preserved build dSYM. This code is absent from ordinary builds.
        if ProcessInfo.processInfo.environment["QVOICE_IOS_DEVICE_DIAGNOSTICS_CRASH_TEST"] == "1" {
            logger.notice("deliberate crash requested for the capture/symbolication lane")
            fatalError("QVOICE_IOS_DEVICE_DIAGNOSTICS_CRASH_TEST: deliberate diagnostics crash")
        }
        if trimmedEnvironmentValue(cloneConditioningAcceptanceEnvironmentKey) == "1" {
            IOSInterruptionRecorder.shared.start()
            Task { @MainActor in
                await runCloneConditioningAcceptance(engine: engine)
            }
            return
        }
        if let rawSpec = trimmedEnvironmentValue(voiceReliabilityTranscriptionEnvironmentKey) {
            Task { @MainActor in
                await runVoiceReliabilityTranscription(rawSpec: rawSpec, engine: engine)
            }
            return
        }
        if let rawSpec = trimmedEnvironmentValue(voiceReliabilityExportEnvironmentKey) {
            Task { @MainActor in
                await runVoiceReliabilityExport(rawSpec: rawSpec, engine: engine)
            }
            return
        }
        if let exportRunID = trimmedEnvironmentValue(
            voiceReliabilityExportCleanupEnvironmentKey
        ) {
            runVoiceReliabilityExportCleanup(exportRunID: exportRunID)
            return
        }
        #endif
        if let enrollName = trimmedEnvironmentValue(enrollVoiceNameEnvironmentKey) {
            Task { @MainActor in
                await runVoiceEnrollment(name: enrollName, engine: engine)
            }
            return
        }
        if let rawLocales = trimmedEnvironmentValue(speechAssetLocalesEnvironmentKey) {
            Task { @MainActor in
                await runSpeechAssetBootstrap(rawLocales: rawLocales)
            }
            return
        }
        if let rawMemorySpec = trimmedEnvironmentValue(memoryQualificationEnvironmentKey) {
            IOSInterruptionRecorder.shared.start()
            Task { @MainActor in
                await runMemoryQualification(rawSpec: rawMemorySpec, engine: engine)
            }
            return
        }
        let spec = parseSpec(ProcessInfo.processInfo.environment[environmentKey] ?? "")
        let uiLanguageHint = trimmedEnvironmentValue(languageEnvKey)
        // Record calls + lifecycle transitions for the sentinel so a doomed run
        // self-reports its cause ("call arrived at t=42s"). Diagnostics-only → inert
        // on user launches.
        IOSInterruptionRecorder.shared.start()
        Task { @MainActor in
            await run(spec: spec, uiLanguageHint: uiLanguageHint, engine: engine)
        }
    }

    // MARK: - Spec parsing

    static func parseSpec(_ raw: String) -> Spec {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var spec = Spec(mode: .custom, variant: .speed, text: defaultText)
        guard !["", "1", "on", "true", "yes"].contains(trimmed.lowercased()) else {
            return spec
        }
        let parts = trimmed
            .split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            .map(String.init)
        if let first = parts.first, let mode = GenerationMode(rawValue: first.lowercased()) {
            spec.mode = mode
        }
        if parts.count >= 2 {
            switch parts[1].lowercased() {
            case "quality", "hq": spec.variant = .quality
            case "speed", "fast", "": spec.variant = .speed
            default: break
            }
        }
        if parts.count >= 3, !parts[2].isEmpty {
            spec.text = parts[2]
        }
        return spec
    }

    // MARK: - Speech assets

    /// Explicit physical-device bootstrap for the on-device Speech assets used by the language
    /// output gate. This path is independent from generation and never runs during a normal app
    /// launch. `AssetInventory` automatically reserves resolved locale assets when it creates the
    /// combined installation request; this code never releases unrelated reservations.
    /// Headless benchmark-fixture voice enrollment — the script-owned replacement for the
    /// retired Files-import UI path. `scripts/ios_device.sh enroll-clone-fixture` stages
    /// `Documents/<name>.wav` plus the mandatory `Documents/<name>.txt` transcript sidecar
    /// (exact bytes preserved, so the enrolled artifact identity is reproducible), launches
    /// the app with `QVOICE_IOS_DEVICE_ENROLL_VOICE_NAME=<name>`, and polls the sentinel.
    /// Enrollment runs the same `enrollPreparedVoice` path the visible recorder uses; the
    /// staged inputs are deleted from Documents only after a clean enrollment.
    private static func runVoiceEnrollment(name: String, engine: TTSEngineStore) async {
        let runID = safeRunID(from: trimmedEnvironmentValue(runIDKey)) ?? "ios-enroll-voice"
        var result = VoiceEnrollmentResult(
            runID: runID,
            requestedName: name,
            startedAt: ISO8601DateFormatter().string(from: Date())
        )
        defer {
            result.finishedAt = ISO8601DateFormatter().string(from: Date())
            writeVoiceEnrollmentSentinel(result, runID: runID)
        }

        guard let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first else {
            result.status = "failed"
            result.failureReason = "documents-directory-unavailable"
            return
        }
        let wavURL = documents.appendingPathComponent("\(name).wav", isDirectory: false)
        let transcriptURL = documents.appendingPathComponent("\(name).txt", isDirectory: false)
        guard FileManager.default.fileExists(atPath: wavURL.path) else {
            result.status = "failed"
            result.failureReason = "staged-wav-missing"
            return
        }
        guard let transcriptData = try? Data(contentsOf: transcriptURL),
              let transcriptRaw = String(data: transcriptData, encoding: .utf8),
              !transcriptRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            // Transcript-backed conditioning is mandatory for fixture identity; an
            // audio-only x-vector enrollment would silently change the benchmark voice.
            result.status = "failed"
            result.failureReason = "staged-transcript-missing-or-empty"
            return
        }
        let transcript = transcriptRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let audioData = try? Data(contentsOf: wavURL) {
            result.stagedAudioSHA256 = SHA256.hash(data: audioData)
                .map { unsafe String(format: "%02x", $0) }.joined()
        }
        result.stagedTranscriptSHA256 = SHA256.hash(data: Data(transcript.utf8))
            .map { unsafe String(format: "%02x", $0) }.joined()

        // Bounded wait for engine bring-up; enrollment needs the prepared backend.
        let readinessDeadline = Date().addingTimeInterval(180)
        while !engine.isReady, Date() < readinessDeadline {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard engine.isReady else {
            result.status = "failed"
            result.failureReason = "engine-not-ready-within-deadline"
            return
        }

        do {
            let voice = try await engine.enrollPreparedVoice(
                name: name,
                audioPath: wavURL.path,
                transcript: transcript
            )
            result.voiceID = voice.id
            result.qualityWarnings = voice.qualityWarnings
            result.status = "pass"
            try? FileManager.default.removeItem(at: wavURL)
            try? FileManager.default.removeItem(at: transcriptURL)
            result.stagedInputsDeleted = true
        } catch {
            result.status = "failed"
            // PA-17: the store refuses enrollment until the device's visible Settings
            // consent is recorded; name that precondition instead of a generic error.
            result.failureReason = error is VoiceCloningConsentRequiredError
                ? Self.cloneConsentNotRecordedReason
                : "enrollment-error"
            // Enrollment errors name the staged reference path (AUD-08).
            result.failureDescription = DiagnosticPrivacy.summary(of: error).description
        }
    }

    private struct VoiceEnrollmentResult: Codable {
        var runID: String
        var requestedName: String
        var startedAt: String
        var finishedAt: String?
        var status: String = "failed"
        var failureReason: String?
        var failureDescription: String?
        var stagedAudioSHA256: String?
        var stagedTranscriptSHA256: String?
        var stagedInputsDeleted: Bool = false
        var voiceID: String?
        var qualityWarnings: [String]?
    }

    private static func writeVoiceEnrollmentSentinel(
        _ record: VoiceEnrollmentResult,
        runID: String
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(record) else {
            logger.error("enroll-voice could not encode completion evidence")
            return
        }
        let fileName = "enroll-voice-done.json"
        let appGroupURL = AppPaths.appSupportDir
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
        writeData(data, to: appGroupURL, label: "voice enrollment (app-group)")

        guard let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else { return }
        let pullableURL = pullableRoot
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
        // This is the final write observed by the host poller.
        writeData(data, to: pullableURL, label: "voice enrollment (pullable)")
    }

    private static func runSpeechAssetBootstrap(rawLocales: String) async {
        let idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
        }

        let runID = safeRunID(from: trimmedEnvironmentValue(runIDKey)) ?? "ios-speech-assets"
        let startedAt = ISO8601DateFormatter().string(from: Date())
        let requestedIdentifiers = speechAssetLocaleIdentifiers(from: rawLocales)
        var result = SpeechAssetBootstrapResult(
            runID: runID,
            startedAt: startedAt,
            requestedLocaleIdentifiers: requestedIdentifiers
        )
        var prepared: [PreparedSpeechAssetModule] = []
        var failureCode: SpeechAssetFailureCode?

        do {
            guard !requestedIdentifiers.isEmpty else {
                throw SpeechAssetBootstrapError(.invalidLocaleList)
            }

            let reservedBefore = await AssetInventory.reservedLocales
            let installedBefore = await DictationTranscriber.installedLocales
            result.maximumReservedLocales = AssetInventory.maximumReservedLocales
            result.reservedLocaleCountBefore = reservedBefore.count
            result.installedLocaleCountBefore = installedBefore.count

            for requestedIdentifier in requestedIdentifiers {
                let requestedLocale = Locale(identifier: requestedIdentifier)
                guard let resolvedLocale = await DictationTranscriber.supportedLocale(
                    equivalentTo: requestedLocale
                ) else {
                    result.locales.append(SpeechAssetLocaleResult(
                        requestedIdentifier: requestedIdentifier
                    ))
                    failureCode = .unsupportedLocale
                    continue
                }

                let module = DictationTranscriber(
                    locale: resolvedLocale,
                    preset: .shortDictation
                )
                let statusBefore = await AssetInventory.status(forModules: [module])
                let resolvedIdentifier = resolvedLocale.identifier
                result.locales.append(SpeechAssetLocaleResult(
                    requestedIdentifier: requestedIdentifier,
                    resolvedIdentifier: resolvedIdentifier,
                    moduleSelectedIdentifiers: module.selectedLocales.map(\.identifier),
                    statusBefore: speechAssetStatusLabel(statusBefore),
                    reservedBefore: containsEquivalentLocale(
                        resolvedLocale,
                        in: reservedBefore
                    ),
                    installedLocalePresentBefore: containsEquivalentLocale(
                        resolvedLocale,
                        in: installedBefore
                    )
                ))
                prepared.append(PreparedSpeechAssetModule(
                    recordIndex: result.locales.count - 1,
                    resolvedLocale: resolvedLocale,
                    module: module
                ))
            }

            guard failureCode == nil, prepared.count == requestedIdentifiers.count else {
                throw SpeechAssetBootstrapError(failureCode ?? .unsupportedLocale)
            }

            let modules: [any SpeechModule] = prepared.map(\.module)
            result.aggregateStatusBefore = speechAssetStatusLabel(
                await AssetInventory.status(forModules: modules)
            )
            if let installationRequest = try await AssetInventory.assetInstallationRequest(
                supporting: modules
            ) {
                result.installationRequestCreated = true
                result.installationAttempted = true
                try await installationRequest.downloadAndInstall()
            }

        } catch let error as SpeechAssetBootstrapError {
            failureCode = error.code
        } catch {
            let nsError = error as NSError
            result.failureDomain = boundedSpeechAssetFailureDomain(nsError.domain)
            result.failureCodeValue = nsError.code
            failureCode = result.installationAttempted ? .downloadFailed : .installationRequestFailed
        }

        // Always re-read the device after the installation attempt. Apple can throw while a
        // system-managed retry continues, and partial installs must remain visible to the caller.
        let assetInventoryReady = await finalizeSpeechAssetBootstrapResult(
            &result,
            prepared: prepared
        )
        result.assetInventoryReady = assetInventoryReady
        if assetInventoryReady, result.vocelloLegacyReady == true {
            result.status = "pass"
            result.failureCode = nil
            result.failureDomain = nil
            result.failureCodeValue = nil
        } else {
            result.status = "failed"
            if failureCode == nil {
                failureCode = assetInventoryReady
                    ? .legacyRecognizerNotReady
                    : .postInstallationVerificationFailed
            }
            result.failureCode = (failureCode ?? .unknown).rawValue
        }
        result.finishedAt = ISO8601DateFormatter().string(from: Date())
        writeSpeechAssetSentinel(result, runID: runID)
    }

    private static func finalizeSpeechAssetBootstrapResult(
        _ result: inout SpeechAssetBootstrapResult,
        prepared: [PreparedSpeechAssetModule]
    ) async -> Bool {
        guard !prepared.isEmpty,
              prepared.count == result.requestedLocaleIdentifiers.count else {
            return false
        }

        let modules: [any SpeechModule] = prepared.map(\.module)
        let reservedAfter = await AssetInventory.reservedLocales
        let installedAfter = await DictationTranscriber.installedLocales
        let aggregateStatusAfter = await AssetInventory.status(forModules: modules)
        var perModuleStatuses: [AssetInventory.Status] = []
        perModuleStatuses.reserveCapacity(prepared.count)
        for preparedModule in prepared {
            perModuleStatuses.append(
                await AssetInventory.status(forModules: [preparedModule.module])
            )
        }

        result.reservedLocaleCountAfter = reservedAfter.count
        result.installedLocaleCountAfter = installedAfter.count
        result.aggregateStatusAfter = speechAssetStatusLabel(aggregateStatusAfter)

        // SFSpeechRecognizer is not Sendable. All AssetInventory awaits above are complete before
        // fresh recognizers are created and read on this @MainActor task.
        let vocelloSelections = VoiceClipTranscriber.liveSelectedCapabilities()
        var allInstalled = aggregateStatusAfter == .installed
        for (preparedModule, statusAfter) in zip(prepared, perModuleStatuses) {
            let installedLocalePresent = containsEquivalentLocale(
                preparedModule.resolvedLocale,
                in: installedAfter
            )
            let reserved = containsEquivalentLocale(
                preparedModule.resolvedLocale,
                in: reservedAfter
            )
            let legacyExact = VoiceClipTranscriber.liveRecognizerObservation(
                for: preparedModule.resolvedLocale
            )
            let vocelloSelection = vocelloSelections.first {
                $0.language == legacyExact.language
            }
            let vocelloReady = vocelloSelection?.isAvailable == true
                && vocelloSelection?.supportsOnDeviceRecognition == true

            result.locales[preparedModule.recordIndex].statusAfter =
                speechAssetStatusLabel(statusAfter)
            result.locales[preparedModule.recordIndex].reservedAfter = reserved
            result.locales[preparedModule.recordIndex].installedLocalePresentAfter =
                installedLocalePresent
            result.locales[preparedModule.recordIndex].legacyRecognizerIdentifier =
                legacyExact.recognizerIdentifier
            result.locales[preparedModule.recordIndex].legacyRecognizerAvailable =
                legacyExact.isAvailable
            result.locales[preparedModule.recordIndex].legacySupportsOnDeviceRecognition =
                legacyExact.supportsOnDeviceRecognition
            result.locales[preparedModule.recordIndex].vocelloSelectedLegacyIdentifier =
                vocelloSelection?.identifier
            result.locales[preparedModule.recordIndex].vocelloSelectedLegacyAvailable =
                vocelloSelection?.isAvailable
            result.locales[preparedModule.recordIndex]
                .vocelloSelectedLegacySupportsOnDeviceRecognition =
                vocelloSelection?.supportsOnDeviceRecognition
            result.locales[preparedModule.recordIndex].vocelloLegacyReady = vocelloReady

            allInstalled = allInstalled
                && statusAfter == .installed
                && installedLocalePresent
        }
        result.vocelloLegacyReady = result.locales.allSatisfy {
            $0.vocelloLegacyReady == true
        }
        return allInstalled
    }

    private static func speechAssetLocaleIdentifiers(from raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !["1", "on", "true", "yes"].contains(trimmed.lowercased()) else {
            return ["de_DE", "es_419", "ja_JP", "zh_CN"]
        }
        var seen: Set<String> = []
        return trimmed.split(separator: ",").compactMap { component in
            let identifier = component.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !identifier.isEmpty,
                  identifier.count <= 32,
                  identifier.unicodeScalars.allSatisfy({ scalar in
                      CharacterSet.alphanumerics.contains(scalar)
                          || scalar == "_"
                          || scalar == "-"
                  }) else {
                return nil
            }
            let key = normalizedLocaleIdentifier(identifier)
            return seen.insert(key).inserted ? identifier : nil
        }
    }

    private static func containsEquivalentLocale(_ locale: Locale, in locales: [Locale]) -> Bool {
        let expected = normalizedLocaleIdentifier(locale.identifier)
        return locales.contains {
            normalizedLocaleIdentifier($0.identifier) == expected
        }
    }

    private static func normalizedLocaleIdentifier(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "-", with: "_").lowercased()
    }

    private static func speechAssetStatusLabel(_ status: AssetInventory.Status) -> String {
        switch status {
        case .unsupported: "unsupported"
        case .supported: "supported"
        case .downloading: "downloading"
        case .installed: "installed"
        @unknown default: "unknown"
        }
    }

    private static func boundedSpeechAssetFailureDomain(_ value: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let bounded = String(value.unicodeScalars.filter { allowed.contains($0) }.prefix(96))
        return bounded.isEmpty ? nil : bounded
    }

    // MARK: - Run

    private static func run(spec: Spec, uiLanguageHint: String?, engine: TTSEngineStore) async {
        let runID = safeRunID(from: ProcessInfo.processInfo.environment[runIDKey]) ?? "device-diagnostics"
        let generationID = UUID()
        let startedAt = Date()
        let modeLabel = spec.mode.rawValue
        let variantLabel = spec.variant.rawValue
        let langLabel = uiLanguageHint ?? "auto"
        let charCount = spec.text.count
        logger.info(
            "start mode=\(modeLabel, privacy: .public) variant=\(variantLabel, privacy: .public) runID=\(runID, privacy: .public) lang=\(langLabel, privacy: .public) chars=\(charCount)"
        )

        // Device/bundle fields read here (MainActor) — UIDevice is MainActor-isolated,
        // so they cannot be struct property defaults under Swift 6 strict concurrency.
        let device = UIDevice.current
        var record = SentinelRecord(
            runID: runID,
            generationID: generationID.uuidString,
            mode: spec.mode.rawValue,
            variant: spec.variant.rawValue,
            promptCharacters: spec.text.count,
            startedAt: ISO8601DateFormatter().string(from: startedAt),
            uiLanguageHint: uiLanguageHint,
            requestedLanguageHint: uiLanguageHint ?? Qwen3SupportedLanguage.auto.rawValue,
            languageHintSource: languageHintSource(for: uiLanguageHint),
            executableSHA256: executableSHA256(),
            deviceModel: device.model,
            machineIdentifier: IOSDeviceSupport.machineIdentifier(),
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            systemName: device.systemName,
            systemVersion: device.systemVersion,
            bundleVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            buildVersion: Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        )
        var activeGenerationID = generationID
        var appTimelineSubmitted = false
        var diagnosticRequest: GenerationRequest?

        do {
            guard spec.variant == .speed else {
                throw DiagnosticsError(
                    "iOS supports only the speed variant (got '\(spec.variant.rawValue)')"
                )
            }
            guard let model = ModelDescriptor.model(for: spec.mode) else {
                throw DiagnosticsError("no model in the contract for mode \(spec.mode.rawValue)")
            }
            record.modelID = model.id
            record.modelName = model.name

            let payload = try await buildPayload(spec: spec, engine: engine)
            if case .custom(let speakerID, _) = payload {
                record.customSpeakerID = speakerID
            }
            let resolvedFixtureDigest = try fixtureDigest(for: payload)
            record.fixtureDigest = resolvedFixtureDigest
            let seed = try diagnosticsSeed()
            try validateDiagnosticsVariation()
            let warmTakes = try diagnosticsWarmTakes()
            let endurance = warmTakes == 40
            if endurance {
                guard seed == 19_790_615, (600...900).contains(spec.text.count),
                      runID.hasPrefix("ios-engine-"), ProcessInfo.processInfo.thermalState == .nominal,
                      !ProcessInfo.processInfo.isLowPowerModeEnabled else {
                    throw DiagnosticsError("Endurance requires a cool, full-power, fixed-seed long benchmark.")
                }
            }
            record.seed = seed
            record.samplingVariation = Qwen3SamplingVariation.expressive.rawValue
            let loadedModelID = engine.loadState.currentModelID
            record.preGenerationModelID = loadedModelID
            record.preGenerationWarmState = loadedModelID == model.id ? "warm" : "cold"

            guard let capabilities = model.qwen3Capabilities else {
                throw DiagnosticsError("model \(model.id) has no declared Qwen3 prompt capabilities")
            }

            if let warmTakes {
                // Multi-take profile sequence (1 cold + N warm in one process, mirroring macOS
                // `vocello bench` profiles). BenchRunContext stamps each take's exact index and
                // cell so os_signpost intervals correlate per take.
                defer { BenchRunContext.clearCurrentTakeFile() }
                let lengthLabel = diagnosticsLengthBucket(characters: spec.text.count)
                let totalTakes = 1 + warmTakes
                var takeRecords: [SentinelTakeRecord] = []
                takeRecords.reserveCapacity(totalTakes)
                var lastResult: GenerationResult?
                var lastWall = 0.0
                var lastRTF = 0.0

                // Use the same foreground activity owner as long-form Studio.
                // Keep the app awake across the short file checks between takes.
                let sequenceStart = ContinuousClock.now
                if endurance { engine.beginSustainedPerformanceActivity() }
                defer {
                    if endurance {
                        engine.endSustainedPerformanceActivity()
                        if record.enduranceSeconds == nil {
                            record.enduranceSeconds = sequenceStart.elapsedSeconds
                            record.takes = takeRecords
                        }
                    }
                }
                for takeIndex in 1...totalTakes {
                    if endurance {
                        try Task.checkCancellation()
                        guard ProcessInfo.processInfo.thermalState != .critical,
                              !ProcessInfo.processInfo.isLowPowerModeEnabled else {
                            throw DiagnosticsError("Endurance stopped for power or thermal state.")
                        }
                    }
                    let takeGenerationID = takeIndex == 1 ? generationID : UUID()
                    activeGenerationID = takeGenerationID
                    let actualWarmState = engine.loadState.currentModelID == model.id ? "warm" : "cold"
                    if endurance, actualWarmState != (takeIndex == 1 ? "cold" : "warm") {
                        throw DiagnosticsError("Endurance requires one cold load and uninterrupted warm reuse.")
                    }
                    let cell = takeIndex == 1
                        ? "\(spec.mode.rawValue)/\(spec.variant.rawValue)/\(lengthLabel)/cold#0"
                        : "\(spec.mode.rawValue)/\(spec.variant.rawValue)/\(lengthLabel)/warm#\(takeIndex - 2)"
                    try BenchRunContext.writeCurrentTakeFile(
                        takeIndex: takeIndex,
                        cell: cell,
                        intendedWarmState: actualWarmState
                    )

                    let outputPath = makeOutputPath(
                        runID: "\(runID)-take-\(takeIndex)",
                        model: model
                    )
                    let request = GenerationRequest(
                        mode: spec.mode,
                        modelID: model.id,
                        text: spec.text,
                        outputPath: outputPath,
                        shouldStream: true,
                        streamingInterval: GenerationSemantics.appStreamingInterval,
                        languageHint: uiLanguageHint,
                        payload: payload,
                        generationID: takeGenerationID,
                        seed: seed,
                        captureCodecTrace: false
                    )
                    diagnosticRequest = request
                    if takeIndex == 1 {
                        let prompt = GenerationSemantics.qwen3PromptAssembly(
                            for: request,
                            capabilities: capabilities
                        )
                        record.resolvedLanguageHint = prompt.language
                        guard let promptDigest = GenerationSemantics.promptAssemblyDigest(prompt) else {
                            throw DiagnosticsError("the resolved prompt assembly could not be digested")
                        }
                        record.resolvedPromptAssemblyDigest = promptDigest
                        record.promptDigestScope = spec.mode == .clone
                            ? "request_without_resolved_clone_transcript"
                            : "resolved"
                    }

                    logger.info(
                        "profile take \(takeIndex)/\(totalTakes) cell=\(cell, privacy: .public)"
                    )
                    await AppGenerationTimeline.shared.recordSubmitted(
                        id: takeGenerationID,
                        mode: spec.mode.rawValue
                    )
                    appTimelineSubmitted = true
                    let started = ContinuousClock.now
                    let result = try await engine.generate(request)
                    await AppGenerationTimeline.shared.recordCompleted(
                        id: takeGenerationID,
                        mode: spec.mode.rawValue,
                        usedStreaming: true,
                        finishReason: result.finishReason?.rawValue,
                        summary: result.telemetrySummary
                    )
                    appTimelineSubmitted = false
                    IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                        generationID: takeGenerationID
                    )
                    let wall = started.elapsedSeconds
                    let rtf = result.durationSeconds > 0 ? wall / result.durationSeconds : 0
                    lastResult = result
                    lastWall = wall
                    lastRTF = rtf
                    try SamplingTakeEvidence.recordCompletedTake(
                        SentinelTakeRecord(
                            takeIndex: takeIndex,
                            generationID: takeGenerationID.uuidString,
                            cell: cell,
                            mode: spec.mode.rawValue,
                            variant: spec.variant.rawValue,
                            modelID: model.id,
                            warmState: actualWarmState,
                            length: lengthLabel,
                            durationSeconds: result.durationSeconds,
                            wallSeconds: wall,
                            realtimeFactor: rtf,
                            finishReason: result.finishReason?.rawValue,
                            fixtureDigest: resolvedFixtureDigest,
                            repeatProof: nil
                        ),
                        in: &takeRecords
                    ) { take in
                        guard endurance else { return }
                        let url = URL(fileURLWithPath: result.audioPath)
                        let audio = try AVAudioFile(forReading: url)
                        guard audio.fileFormat.sampleRate == 24_000, audio.fileFormat.channelCount == 1 else {
                            throw DiagnosticsError("Endurance output has unexpected audio metadata.")
                        }
                        let digests = try SamplingTakeEvidence.publishedAudioDigests(at: url, frames: audio.length)
                        take.repeatProof = RepeatProof(
                            pcmSHA256: digests.pcm, fileSHA256: digests.file, frames: audio.length,
                            thermalState: thermalStateLabel(ProcessInfo.processInfo.thermalState),
                            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
                        )
                    }
                    if endurance {
                        // Keep the offending take in the partial sentinel. Once a fixed
                        // control changes, additional repeats cannot qualify this run.
                        try Task.checkCancellation()
                        let receipt = RequestReceiptObservation(stringFlags: result.diagnosticStringFlags)
                        guard result.usedStreaming, let characters = receipt.targetTextCharacters,
                              (600...900).contains(characters), let digest = receipt.targetTextDigest,
                              digest.count == 64, takeIndex == 1 || digest == record.requestReceipt?.targetTextDigest else {
                            throw DiagnosticsError("Endurance needs the same long, normalized streaming request.")
                        }
                        if takeIndex == 1 { record.requestReceipt = receipt }
                        guard let repeatProof = takeRecords.last?.repeatProof, let first = takeRecords.first?.repeatProof,
                              result.finishReason == .eos, repeatProof.frames == first.frames,
                              repeatProof.pcmSHA256 == first.pcmSHA256 else {
                            throw DiagnosticsError("Endurance output or end-of-sequence changed.")
                        }
                        let allowedStates = ["nominal", "fair", "serious"]
                        guard !repeatProof.lowPower, allowedStates.contains(repeatProof.thermalState),
                              let peak = result.telemetrySummary?.thermalState?.worst,
                              allowedStates.contains(peak) else {
                            throw DiagnosticsError("Endurance stopped for power or thermal state.")
                        }
                    }
                    let finishLabel = result.finishReason?.rawValue ?? "?"
                    logger.info(
                        "profile take \(takeIndex)/\(totalTakes) done audio=\(result.durationSeconds, format: .fixed(precision: 2))s rtf=\(rtf, format: .fixed(precision: 2)) finish=\(finishLabel, privacy: .public)"
                    )
                }

                if endurance { record.enduranceSeconds = sequenceStart.elapsedSeconds }
                record.status = "ok"
                record.takes = takeRecords
                if let lastResult {
                    record.durationSeconds = lastResult.durationSeconds
                    record.wallSeconds = lastWall
                    record.realtimeFactor = lastRTF
                    record.finishReason = lastResult.finishReason?.rawValue
                    record.requestReceipt = RequestReceiptObservation(
                        stringFlags: lastResult.diagnosticStringFlags
                    )
                    let audioURL = URL(fileURLWithPath: lastResult.audioPath)
                    try mirrorOutputToPullableDiagnostics(audioURL, runID: runID)
                    record.outputEvidence = try makeOutputEvidence(for: audioURL)
                }
            } else {
                // Do not explicitly load or prime here. `engine.generate` enters the native
                // per-generation telemetry session before model load, prewarm, and clone
                // conditioning. Preloading from this runner would hide the cold model-loading
                // peak and clone preparation from the benchmark's clock and sampler.

                let outputPath = makeOutputPath(runID: runID, model: model)
                let request = GenerationRequest(
                    mode: spec.mode,
                    modelID: model.id,
                    text: spec.text,
                    outputPath: outputPath,
                    shouldStream: true,
                    streamingInterval: GenerationSemantics.appStreamingInterval,
                    languageHint: uiLanguageHint,
                    payload: payload,
                    generationID: generationID,
                    seed: seed,
                    captureCodecTrace: ProcessInfo.processInfo.environment[
                        voiceReliabilityCodecTraceEnvironmentKey
                    ] == "1"
                )
                diagnosticRequest = request
                let prompt = GenerationSemantics.qwen3PromptAssembly(
                    for: request,
                    capabilities: capabilities
                )
                record.resolvedLanguageHint = prompt.language
                // One definition with the engine row's note (`promptAssemblyDigest`).
                guard let promptDigest = GenerationSemantics.promptAssemblyDigest(prompt) else {
                    throw DiagnosticsError("the resolved prompt assembly could not be digested")
                }
                record.resolvedPromptAssemblyDigest = promptDigest
                record.promptDigestScope = spec.mode == .clone
                    ? "request_without_resolved_clone_transcript"
                    : "resolved"

                let resolvedHintLabel = record.resolvedLanguageHint ?? "?"
                logger.info("generating resolvedLanguage=\(resolvedHintLabel, privacy: .public)")
                // Headless diagnostics still execute in the production app process. Record the real
                // submit/completion lifecycle so iOS benchmark evidence proves both app and engine
                // ownership. Do not synthesize player milestones: this lane never schedules playback.
                await AppGenerationTimeline.shared.recordSubmitted(
                    id: generationID,
                    mode: spec.mode.rawValue
                )
                appTimelineSubmitted = true
                let started = ContinuousClock.now
                let result = try await engine.generate(request)
                await AppGenerationTimeline.shared.recordCompleted(
                    id: generationID,
                    mode: spec.mode.rawValue,
                    usedStreaming: true,
                    finishReason: result.finishReason?.rawValue,
                    summary: result.telemetrySummary
                )
                appTimelineSubmitted = false
                let wall = started.elapsedSeconds
                // Standard real-time factor: wall ÷ audio, lower is faster.
                let rtf = result.durationSeconds > 0 ? wall / result.durationSeconds : 0

                record.status = "ok"
                record.durationSeconds = result.durationSeconds
                record.wallSeconds = wall
                record.realtimeFactor = rtf
                record.finishReason = result.finishReason?.rawValue
                record.requestReceipt = RequestReceiptObservation(
                    stringFlags: result.diagnosticStringFlags
                )
                let finishLabel = result.finishReason?.rawValue ?? "?"
                logger.info(
                    "completed audio=\(result.durationSeconds, format: .fixed(precision: 2))s rtf=\(rtf, format: .fixed(precision: 2)) finish=\(finishLabel, privacy: .public)"
                )

                if shouldVerifyOutput,
                   let resolvedHint = record.resolvedLanguageHint,
                   let expectedLanguage = resolvedLanguageHint(for: resolvedHint) {
                    let verification = await GenerationOutputVerifier.verify(
                        audioURL: URL(fileURLWithPath: result.audioPath),
                        expectedScript: spec.text,
                        expectedLanguage: expectedLanguage
                    )
                    record.outputVerification = verification
                    // The rate `pass` reads (WER v2, or CER for Chinese, Japanese and Korean).
                    let gatedRateLabel = verification.accuracyMetric == .characterErrorRate ? "cer" : "wer"
                    let gatedRate = verification.accuracyValue.map {
                        $0.formatted(.number.precision(.fractionLength(2)))
                    } ?? "unavailable"
                    logger.info(
                        "output verify pass=\(verification.pass) lang=\(verification.languagePass) \(gatedRateLabel, privacy: .public)=\(gatedRate, privacy: .public) score=\(verification.languageMatchScore, format: .fixed(precision: 2))"
                    )
                }

                let audioURL = URL(fileURLWithPath: result.audioPath)
                let outputEvidence = try makeOutputEvidence(for: audioURL)
                try mirrorOutputToPullableDiagnostics(audioURL, runID: runID)
                record.outputEvidence = outputEvidence
                if let verification = record.outputVerification {
                    record.languageASRGate = verification.languageASRGateResult(
                        evidenceDigest: outputEvidence.sha256
                    )
                }
            }
        } catch is CancellationError {
            if appTimelineSubmitted {
                await AppGenerationTimeline.shared.recordFailed(
                    id: activeGenerationID,
                    finishReason: .cancelled
                )
            }
            record.status = "error"
            record.error = "cancelled"
            let evidence = await terminalFailureEvidence(
                request: diagnosticRequest,
                generationID: activeGenerationID,
                runID: runID,
                script: spec.text,
                fallbackFailureCode: "cancelled",
                engine: engine
            )
            record.apply(evidence)
            logger.error("cancelled runID=\(runID, privacy: .public)")
        } catch {
            if appTimelineSubmitted {
                await AppGenerationTimeline.shared.recordFailed(id: activeGenerationID)
            }
            record.status = "error"
            // The pullable sentinel keeps the typed summary, not error text (AUD-08).
            // A code-owned precondition keeps its redacted message: the lane scripts
            // print only this field, and every such message would share one summary.
            record.error = (error as? DiagnosticsError).map {
                DiagnosticPrivacy.redactedText($0.message)
            } ?? DiagnosticPrivacy.summary(of: error).description
            let metadata = GenerationFailureDiagnosticLogger.errorMetadata(for: error)
            let evidence = await terminalFailureEvidence(
                request: diagnosticRequest,
                generationID: activeGenerationID,
                runID: runID,
                script: spec.text,
                // PA-17: a clone cell refused because the phone's visible Settings
                // consent is off names that precondition, like fixture enrollment.
                fallbackFailureCode: error is VoiceCloningConsentRequiredError
                    ? Self.cloneConsentNotRecordedReason
                    : metadata.code,
                engine: engine
            )
            record.apply(evidence)
            let errorSummary = record.error ?? "error"
            logger.error("failed runID=\(runID, privacy: .public) error=\(errorSummary, privacy: .public)")
        }

        record.finishedAt = ISO8601DateFormatter().string(from: Date())
        let interruptions = IOSInterruptionRecorder.shared.snapshot()
        if !interruptions.isEmpty {
            record.interruptions = interruptions
            if record.status == "ok" {
                record.status = "error"
                record.error = "diagnostic run was interrupted (\(interruptions.count) event(s))"
            }
        }
        writeSentinel(record, runID: runID)
    }

    private static func terminalFailureEvidence(
        request: GenerationRequest?,
        generationID: UUID,
        runID: String,
        script: String,
        fallbackFailureCode: String,
        engine: TTSEngineStore
    ) async -> FailureEvidenceCapture {
        IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
            generationID: generationID
        )
        let records = telemetryRecords(generationID: generationID)
        let terminal = GenerationTerminalDiagnosticEvidence.snapshot(from: records)
        let codecReplay: CodecReplayComparison?
        if let request,
           let terminal,
           requiresCodecReplay(terminal.audioQC) {
            codecReplay = await replayCodecTraceIfAvailable(
                request: request,
                generationID: generationID,
                runID: runID,
                script: script,
                evidence: terminal,
                engine: engine
            )
        } else {
            codecReplay = nil
        }
        if codecReplay != nil {
            IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                generationID: generationID
            )
        }
        return FailureEvidenceCapture(
            requestReceipt: terminal?.requestReceipt.map(RequestReceiptObservation.init(receipt:)),
            audioQC: terminal?.audioQC,
            failureCode: terminal?.failureCode ?? safeFailureCode(fallbackFailureCode),
            failureClassification: terminal?.classification.rawValue
                ?? GenerationTerminalDiagnosticEvidence.Classification
                    .unmaterializedUnknown.rawValue,
            diagnosticArtifacts: terminal?.diagnosticArtifacts ?? [],
            codecReplay: codecReplay
        )
    }

    private static func replayCodecTraceIfAvailable(
        request: GenerationRequest,
        generationID: UUID,
        runID: String,
        script: String,
        evidence: GenerationTerminalDiagnosticEvidence,
        engine: TTSEngineStore
    ) async -> CodecReplayComparison? {
        guard let traceEvidence = evidence.diagnosticArtifacts.first(where: {
            $0.kind == .codecTrace
        }),
        traceEvidence.complete == true,
        let ranges = traceEvidence.codecChunkRanges,
        !ranges.isEmpty else {
            return nil
        }
        do {
            let trace = try StartupReliabilityDiagnosticEvidence.loadCodecTrace(
                appSupportDirectory: AppPaths.appSupportDir,
                runID: runID,
                generationID: generationID
            )
            let replay = try await engine.replayStartupReliabilityCodecTrace(
                request: request,
                frames: trace.frames,
                incrementalRanges: ranges
            )
            let expectedPauseCount = PersistedWAVAudioQCAnalyzer.expectedPauseCount(in: script)
            let incremental = try StartupReliabilityDiagnosticEvidence.persistReplayAudio(
                samples: replay.incrementalAudio,
                sampleRate: replay.sampleRate,
                kind: .incrementalReplayAudio,
                appSupportDirectory: AppPaths.appSupportDir,
                runID: runID,
                generationID: generationID,
                expectedPauseCount: expectedPauseCount
            )
            let full = try StartupReliabilityDiagnosticEvidence.persistReplayAudio(
                samples: replay.fullAudio,
                sampleRate: replay.sampleRate,
                kind: .fullReplayAudio,
                appSupportDirectory: AppPaths.appSupportDir,
                runID: runID,
                generationID: generationID,
                expectedPauseCount: expectedPauseCount
            )
            return CodecReplayComparison(
                status: "complete",
                failureCode: nil,
                traceSHA256: traceEvidence.sha256,
                ranges: ranges,
                incrementalArtifact: incremental.0,
                incrementalAudioQC: incremental.1,
                fullArtifact: full.0,
                fullAudioQC: full.1
            )
        } catch {
            return CodecReplayComparison(
                status: "failed",
                failureCode: GenerationFailureDiagnosticLogger.errorMetadata(for: error).code,
                traceSHA256: traceEvidence.sha256,
                ranges: ranges,
                incrementalArtifact: nil,
                incrementalAudioQC: nil,
                fullArtifact: nil,
                fullAudioQC: nil
            )
        }
    }

    private static func requiresCodecReplay(_ report: AudioQCReport?) -> Bool {
        guard let report else { return false }
        if report.verdict != .pass
            || report.instabilityVerdict != .pass
            || report.writtenOutputVerdict != .pass {
            return true
        }
        return report.chunkQC?.contains(where: { $0.verdict == .fail }) == true
    }

    private static func telemetryRecords(generationID: UUID) -> [GenerationTelemetryRecord] {
        let url = AppPaths.appSupportDir
            .appendingPathComponent("diagnostics/engine/generations.jsonl", isDirectory: false)
        guard let rows = try? IOSPullableDiagnosticsMirror.generationRows(at: url, generationID: generationID)
        else { return [] }
        let decoder = JSONDecoder()
        return rows.compactMap { data in
            guard let record = try? decoder.decode(GenerationTelemetryRecord.self, from: data),
                  record.layer == .engine,
                  record.generationID == generationID.uuidString else { return nil }
            return record
        }
    }

    private static func safeFailureCode(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let bounded = String(raw.unicodeScalars.filter { allowed.contains($0) }.prefix(96))
        return bounded.isEmpty ? "unknown_failure" : bounded
    }

    #if QVOICE_DEVICE_DIAGNOSTICS
    /// Two-take, local-only proof that the owned Qwen runtime keeps transcript-backed and
    /// x-vector-only clone conditioning semantically distinct on the same physical-device
    /// process. The canonical saved voice is read but never modified. The audio-only take uses
    /// a purpose-owned copy with no transcript sidecar and removes that copy before PASS.
    private static func runCloneConditioningAcceptance(engine: TTSEngineStore) async {
        let runID = safeRunID(from: trimmedEnvironmentValue(runIDKey))
            ?? "clone-conditioning-acceptance"
        let scratchDirectory = cloneConditioningScratchDirectory()
        var failureCode = CloneConditioningAcceptanceFailureCode.invalidEnvironment
        var completedTakeCount = 0
        var failedTakeIndex: Int?
        let startedAt = ISO8601DateFormatter().string(from: Date())
        defer { BenchRunContext.clearCurrentTakeFile() }

        do {
            guard NativeTelemetryMode.current() == .verbose, TelemetryGate.resolvedEnabled else {
                throw DiagnosticsError("clone-conditioning acceptance requires verbose telemetry")
            }
            // Every acceptance take is a clone take: refuse before any model or
            // fixture work when the phone has no recorded cloning consent.
            guard VoiceCloningConsentPolicy(defaults: .standard).isConsentRecorded else {
                failureCode = .cloneConsentNotRecorded
                throw DiagnosticsError("clone-conditioning acceptance requires recorded cloning consent")
            }
            guard let voiceID = trimmedEnvironmentValue(cloneVoiceIDEnvKey),
                  let expectedAudioSHA256 = validatedSHA256EnvironmentValue(
                    expectedCloneAudioSHA256EnvironmentKey
                  ),
                  let expectedTranscriptSHA256 = validatedSHA256EnvironmentValue(
                    expectedCloneTranscriptSHA256EnvironmentKey
                  ) else {
                throw DiagnosticsError("clone-conditioning acceptance fixture identity is incomplete")
            }
            guard let model = ModelDescriptor.model(for: .clone),
                  let capabilities = model.qwen3Capabilities,
                  capabilities.supportsXVectorOnlyClone else {
                failureCode = .runtimeCapabilityUnavailable
                throw DiagnosticsError("the active clone model does not support x-vector-only conditioning")
            }

            failureCode = .fixtureUnavailable
            let voices = try await engine.listPreparedVoices()
            guard let voice = voices.first(where: { $0.id == voiceID }),
                  let transcript = try voice.loadTranscript(),
                  !transcript.isEmpty else {
                throw DiagnosticsError("the exact transcript-backed clone fixture is unavailable")
            }
            let sourceAudioURL = URL(fileURLWithPath: voice.audioPath)
            guard try sha256Hex(for: sourceAudioURL) == expectedAudioSHA256,
                  sha256Hex(forText: transcript) == expectedTranscriptSHA256 else {
                failureCode = .fixtureIdentityMismatch
                throw DiagnosticsError("the clone fixture digest does not match the acceptance contract")
            }

            failureCode = .scratchPreparationFailed
            let fileManager = FileManager.default
            try? fileManager.removeItem(at: scratchDirectory)
            try fileManager.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
            let scratchAudioURL = scratchDirectory.appendingPathComponent(
                "reference.wav",
                isDirectory: false
            )
            try copyAtomically(sourceAudioURL, to: scratchAudioURL)
            let scratchTranscriptURL = scratchAudioURL
                .deletingPathExtension()
                .appendingPathExtension("txt")
            try? fileManager.removeItem(at: scratchTranscriptURL)
            guard try sha256Hex(for: scratchAudioURL) == expectedAudioSHA256,
                  !fileManager.fileExists(atPath: scratchTranscriptURL.path) else {
                throw DiagnosticsError("the audio-only scratch fixture is not exact")
            }

            let plans = [
                CloneConditioningAcceptancePlan(
                    takeIndex: 1,
                    cell: "clone/speed/conditioning/transcript-backed",
                    expectedConditioningMode: "transcript_backed",
                    expectedTranscriptMode: "inline",
                    expectedArtifactScope: "saved_voice",
                    expectedTranscriptBacked: true,
                    expectedXVectorOnly: false,
                    reference: CloneReference(
                        audioPath: sourceAudioURL.path,
                        transcript: transcript,
                        preparedVoiceID: voice.id
                    )
                ),
                CloneConditioningAcceptancePlan(
                    takeIndex: 2,
                    cell: "clone/speed/conditioning/x-vector-only",
                    expectedConditioningMode: "x_vector_only",
                    expectedTranscriptMode: "none",
                    expectedArtifactScope: "transient_reference",
                    expectedTranscriptBacked: false,
                    expectedXVectorOnly: true,
                    reference: CloneReference(
                        audioPath: scratchAudioURL.path,
                        transcript: nil,
                        preparedVoiceID: nil
                    )
                ),
            ]
            var takeResults: [CloneConditioningAcceptanceTakeResult] = []
            let seed: UInt64 = 19_790_615

            logger.info("clone-conditioning start runID=\(runID, privacy: .public) takes=2")
            for plan in plans {
                failedTakeIndex = plan.takeIndex
                let actualWarmState = engine.loadState.currentModelID == model.id ? "warm" : "cold"
                failureCode = .takeIdentityUnavailable
                try BenchRunContext.writeCurrentTakeFile(
                    takeIndex: plan.takeIndex,
                    cell: plan.cell,
                    intendedWarmState: actualWarmState
                )
                let generationID = UUID()
                let outputFileName = unsafe String(
                    format: "take-%02d-%@.wav",
                    plan.takeIndex,
                    plan.expectedConditioningMode
                )
                let outputPath = makeCloneConditioningOutputPath(
                    scratchDirectory: scratchDirectory,
                    outputFileName: outputFileName
                )
                let request = GenerationRequest(
                    mode: .clone,
                    modelID: model.id,
                    text: defaultText,
                    outputPath: outputPath,
                    shouldStream: true,
                    streamingInterval: GenerationSemantics.appStreamingInterval,
                    languageHint: Qwen3SupportedLanguage.english.rawValue,
                    payload: .clone(reference: plan.reference),
                    generationID: generationID,
                    seed: seed
                )
                let promptAssemblyDigest = try digest(
                    GenerationSemantics.qwen3PromptAssembly(for: request, capabilities: capabilities)
                )

                var appTimelineSubmitted = false
                do {
                    failureCode = .generationFailed
                    await AppGenerationTimeline.shared.recordSubmitted(
                        id: generationID,
                        mode: GenerationMode.clone.rawValue
                    )
                    appTimelineSubmitted = true
                    let generationStartedAt = ContinuousClock.now
                    let result = try await engine.generate(request)
                    await AppGenerationTimeline.shared.recordCompleted(
                        id: generationID,
                        mode: GenerationMode.clone.rawValue,
                        usedStreaming: result.usedStreaming,
                        finishReason: result.finishReason?.rawValue,
                        summary: result.telemetrySummary
                    )
                    appTimelineSubmitted = false
                    IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                        generationID: generationID
                    )

                    failureCode = .conditioningContractFailed
                    let booleans = result.diagnosticBooleanFlags
                    let strings = result.diagnosticStringFlags
                    let promptMaterialized = booleans["clone_prompt_artifact_hit"] == true
                        || booleans["clone_prompt_memory_hit"] == true
                        || booleans["clone_prompt_built"] == true
                    guard booleans["clone_transcript_backed"] == plan.expectedTranscriptBacked,
                          booleans["clone_x_vector_only"] == plan.expectedXVectorOnly,
                          booleans["clone_optimized_handler_used"] == true,
                          strings["clone_conditioning_mode"] == plan.expectedConditioningMode,
                          strings["clone_transcript_mode"] == plan.expectedTranscriptMode,
                          strings["clone_prompt_artifact_scope"] == plan.expectedArtifactScope,
                          strings["qwen3_supports_x_vector_only_clone"] == "true",
                          promptMaterialized else {
                        throw DiagnosticsError("the runtime clone-conditioning flags are inconsistent")
                    }

                    let audioURL = URL(fileURLWithPath: result.audioPath)
                    failureCode = .outputValidationFailed
                    let outputEvidence = try makeOutputEvidence(
                        for: audioURL,
                        artifactRelativePath: "outputs/\(outputFileName)"
                    )
                    let outputVerification = await GenerationOutputVerifier.verify(
                        audioURL: audioURL,
                        expectedScript: defaultText,
                        expectedLanguage: .english
                    )
                    guard outputVerification.pass else {
                        throw DiagnosticsError("clone-conditioning output verification failed")
                    }

                    failureCode = .telemetryValidationFailed
                    _ = try requireQualificationTelemetry(
                        generationID: generationID,
                        expectedMode: .clone,
                        expectedModelID: model.id,
                        expectedCell: plan.cell,
                        expectedTakeIndex: plan.takeIndex
                    )
                    failureCode = .outputMirrorFailed
                    _ = try mirrorQualificationOutput(
                        audioURL,
                        runID: runID,
                        outputFileName: outputFileName
                    )
                    IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                        generationID: generationID
                    )

                    takeResults.append(
                        CloneConditioningAcceptanceTakeResult(
                            takeIndex: plan.takeIndex,
                            generationID: generationID.uuidString,
                            cell: plan.cell,
                            mode: GenerationMode.clone.rawValue,
                            modelID: model.id,
                            conditioningMode: strings["clone_conditioning_mode"] ?? "",
                            transcriptMode: strings["clone_transcript_mode"] ?? "",
                            promptArtifactScope: strings["clone_prompt_artifact_scope"] ?? "",
                            transcriptBacked: booleans["clone_transcript_backed"] == true,
                            xVectorOnly: booleans["clone_x_vector_only"] == true,
                            supportsXVectorOnlyClone: true,
                            optimizedHandlerUsed: booleans["clone_optimized_handler_used"] == true,
                            promptMaterialized: promptMaterialized,
                            conditioningReused: booleans["clone_conditioning_reused"] == true,
                            preparedCloneCacheHit: booleans["prepared_clone_cache_hit"] == true,
                            referenceAudioSHA256: expectedAudioSHA256,
                            promptAssemblySHA256: promptAssemblyDigest,
                            wallSeconds: generationStartedAt.elapsedSeconds,
                            outputFileName: outputFileName,
                            outputEvidence: outputEvidence,
                            outputVerification: outputVerification
                        )
                    )
                    completedTakeCount = takeResults.count
                    failedTakeIndex = nil
                    let conditioningMode = plan.expectedConditioningMode
                    logger.info(
                        "clone-conditioning take \(plan.takeIndex)/2 \(conditioningMode, privacy: .public) PASS"
                    )
                } catch is CancellationError {
                    if appTimelineSubmitted {
                        await AppGenerationTimeline.shared.recordFailed(
                            id: generationID,
                            finishReason: .cancelled
                        )
                    }
                    IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                        generationID: generationID
                    )
                    throw CancellationError()
                } catch {
                    if error is VoiceCloningConsentRequiredError {
                        failureCode = .cloneConsentNotRecorded
                    }
                    if appTimelineSubmitted {
                        await AppGenerationTimeline.shared.recordFailed(id: generationID)
                    }
                    IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                        generationID: generationID
                    )
                    throw error
                }
            }

            failureCode = .conditioningContractFailed
            guard takeResults.count == 2,
                  takeResults[0].promptAssemblySHA256 != takeResults[1].promptAssemblySHA256 else {
                throw DiagnosticsError("clone-conditioning prompt identities were not distinct")
            }
            failureCode = .interrupted
            let interruptions = IOSInterruptionRecorder.shared.snapshot()
            guard interruptions.isEmpty else {
                throw DiagnosticsError("clone-conditioning acceptance was interrupted")
            }
            failureCode = .scratchCleanupFailed
            try fileManager.removeItem(at: scratchDirectory)
            guard !fileManager.fileExists(atPath: scratchDirectory.path) else {
                throw DiagnosticsError("clone-conditioning scratch cleanup was incomplete")
            }

            let terminal = CloneConditioningAcceptanceResult(
                runID: runID,
                startedAt: startedAt,
                finishedAt: ISO8601DateFormatter().string(from: Date()),
                seed: seed,
                samplingVariation: Qwen3SamplingVariation.expressive.rawValue,
                voiceIDDigest: sha256Hex(forText: voice.id),
                referenceAudioSHA256: expectedAudioSHA256,
                referenceTranscriptSHA256: expectedTranscriptSHA256,
                scratchCleanupVerified: true,
                takes: takeResults
            )
            failureCode = .resultWriteFailed
            try writeCloneConditioningResult(terminal, runID: runID)
            logger.info("clone-conditioning PASS runID=\(runID, privacy: .public)")
        } catch {
            try? FileManager.default.removeItem(at: scratchDirectory)
            let failure = CloneConditioningAcceptanceFailure(
                runID: runID,
                failedAt: ISO8601DateFormatter().string(from: Date()),
                failureCode: failureCode.rawValue,
                completedTakeCount: completedTakeCount,
                expectedTakeCount: 2,
                failedTakeIndex: failedTakeIndex
            )
            try? writeCloneConditioningFailure(failure, runID: runID)
            let code = failureCode.rawValue
            logger.error(
                "clone-conditioning FAIL code=\(code, privacy: .public) completed=\(completedTakeCount)/2"
            )
        }
    }
    #endif

    /// Executes the canonical retained-memory plan in one app/engine process.
    /// `memory-qualification-result.json` remains the only PASS barrier. A failed
    /// run writes a separate bounded status marker so the host can stop polling;
    /// that marker is never accepted by history publication.
    private static func runMemoryQualification(rawSpec: String, engine: TTSEngineStore) async {
        let environmentRunID = safeRunID(from: trimmedEnvironmentValue(runIDKey))
        var failureCode = IOSMemoryQualificationFailureCode.invalidPlan
        var completedTakeCount = 0
        var activeTake: IOSMemoryQualificationTake?
        do {
            let plan = try IOSMemoryQualificationSpec.decodeAndValidate(rawSpec)
            failureCode = .runIdentityMismatch
            guard safeRunID(from: trimmedEnvironmentValue(runIDKey)) == plan.runID else {
                throw DiagnosticsError("memory qualification runID does not match the launch environment")
            }
            failureCode = .telemetryUnavailable
            guard NativeTelemetryMode.current() == .verbose, TelemetryGate.resolvedEnabled else {
                throw DiagnosticsError("memory qualification requires verbose native telemetry")
            }
            failureCode = .cloneVoiceUnavailable
            guard trimmedEnvironmentValue(cloneVoiceIDEnvKey) != nil else {
                throw DiagnosticsError(
                    "memory qualification requires \(cloneVoiceIDEnvKey) with an exact saved voice ID"
                )
            }
            // Refuse before the first take rather than after the Built-in and
            // Design takes already ran when a planned clone take would be refused.
            if plan.takes.contains(where: { $0.mode == GenerationMode.clone.rawValue }),
               !VoiceCloningConsentPolicy(defaults: .standard).isConsentRecorded {
                failureCode = .cloneConsentNotRecorded
                throw DiagnosticsError("memory qualification requires recorded cloning consent")
            }
            failureCode = .corpusUnavailable
            guard let text = BenchMatrixSpec.text(for: plan.length) else {
                throw DiagnosticsError("memory qualification corpus is missing \(plan.length)")
            }

            let startedAt = ISO8601DateFormatter().string(from: Date())
            var takeResults: [MemoryQualificationTakeResult] = []
            var fixtureDigests: [String: String] = [:]
            defer { BenchRunContext.clearCurrentTakeFile() }

            let planRunID = plan.runID
            logger.info("device-memory start runID=\(planRunID, privacy: .public) takes=\(plan.takes.count)")
            for plannedTake in plan.takes {
                activeTake = plannedTake
                failureCode = .modeUnavailable
                guard let mode = GenerationMode(rawValue: plannedTake.mode),
                      let model = ModelDescriptor.model(for: mode) else {
                    throw DiagnosticsError("memory qualification mode/model is unavailable")
                }
                failureCode = .fixtureUnavailable
                let payload = try await buildPayload(
                    spec: Spec(mode: mode, variant: .speed, text: text),
                    engine: engine
                )
                if let digest = try fixtureDigest(for: payload) {
                    fixtureDigests[mode.rawValue] = digest
                }

                let actualWarmState = engine.loadState.currentModelID == model.id ? "warm" : "cold"
                failureCode = .takeIdentityUnavailable
                try BenchRunContext.writeCurrentTakeFile(
                    takeIndex: plannedTake.takeIndex,
                    cell: plannedTake.cell,
                    intendedWarmState: actualWarmState
                )

                let generationID = UUID()
                let outputFileName = unsafe String(
                    format: "take-%02d-%@-speed-medium-retained-%d.wav",
                    plannedTake.takeIndex,
                    plannedTake.mode,
                    plannedTake.repetition
                )
                let outputPath = makeQualificationOutputPath(
                    runID: plan.runID,
                    model: model,
                    outputFileName: outputFileName
                )
                let request = GenerationRequest(
                    mode: mode,
                    modelID: model.id,
                    text: text,
                    outputPath: outputPath,
                    shouldStream: true,
                    streamingInterval: GenerationSemantics.appStreamingInterval,
                    languageHint: nil,
                    payload: payload,
                    generationID: generationID,
                    seed: plan.seed
                )

                var appTimelineSubmitted = false
                do {
                    failureCode = .generationFailed
                    await AppGenerationTimeline.shared.recordSubmitted(
                        id: generationID,
                        mode: mode.rawValue
                    )
                    appTimelineSubmitted = true
                    let started = ContinuousClock.now
                    let result = try await engine.generate(request)
                    await AppGenerationTimeline.shared.recordCompleted(
                        id: generationID,
                        mode: mode.rawValue,
                        usedStreaming: result.usedStreaming,
                        finishReason: result.finishReason?.rawValue,
                        summary: result.telemetrySummary
                    )
                    appTimelineSubmitted = false

                    // Export the exact just-completed rows before validating them. A
                    // fail-closed qualification must still preserve the row and raw
                    // sample sidecar that explain which contract check rejected it.
                    IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                        generationID: generationID
                    )

                    let audioURL = URL(fileURLWithPath: result.audioPath)
                    failureCode = .outputValidationFailed
                    _ = try makeOutputEvidence(for: audioURL)
                    failureCode = .telemetryValidationFailed
                    let engineRecord: GenerationTelemetryRecord
                    do {
                        engineRecord = try requireQualificationTelemetry(
                            generationID: generationID,
                            expectedMode: mode,
                            expectedModelID: model.id,
                            expectedCell: plannedTake.cell,
                            expectedTakeIndex: plannedTake.takeIndex
                        )
                    } catch let validationError as QualificationTelemetryValidationError {
                        failureCode = validationError.failureCode
                        throw validationError
                    }
                    failureCode = .outputMirrorFailed
                    let pullableOutput = try mirrorQualificationOutput(
                        audioURL,
                        runID: plan.runID,
                        outputFileName: outputFileName
                    )
                    guard pullableOutput.lastPathComponent == outputFileName else {
                        throw DiagnosticsError("memory qualification output mirror identity changed")
                    }
                    IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                        generationID: generationID
                    )

                    let wallSeconds = started.elapsedSeconds
                    takeResults.append(
                        MemoryQualificationTakeResult(
                            takeIndex: plannedTake.takeIndex,
                            generationID: generationID.uuidString,
                            cell: plannedTake.cell,
                            mode: mode.rawValue,
                            modelID: model.id,
                            variant: plan.variant,
                            length: plan.length,
                            warmState: engineRecord.warmState?.rawValue ?? actualWarmState,
                            repetition: plannedTake.repetition,
                            audioSeconds: result.durationSeconds,
                            wallSeconds: wallSeconds,
                            firstChunkMS: engineRecord.firstPublishedChunkMS.map(Double.init),
                            outputFileName: outputFileName,
                            environment: qualificationEnvironment(from: engineRecord.summary)
                        )
                    )
                    completedTakeCount = takeResults.count
                    activeTake = nil
                    let cell = plannedTake.cell
                    logger.info(
                        "device-memory take \(plannedTake.takeIndex)/9 \(cell, privacy: .public) \(actualWarmState, privacy: .public) PASS"
                    )
                } catch is CancellationError {
                    if appTimelineSubmitted {
                        await AppGenerationTimeline.shared.recordFailed(
                            id: generationID,
                            finishReason: .cancelled
                        )
                    }
                    IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                        generationID: generationID
                    )
                    throw CancellationError()
                } catch {
                    if error is VoiceCloningConsentRequiredError {
                        failureCode = .cloneConsentNotRecorded
                    }
                    if appTimelineSubmitted {
                        await AppGenerationTimeline.shared.recordFailed(id: generationID)
                    }
                    IOSPullableDiagnosticsMirror.syncGenerationTelemetryIfEnabled(
                        generationID: generationID
                    )
                    throw error
                }
            }

            failureCode = .interrupted
            let interruptions = IOSInterruptionRecorder.shared.snapshot()
            guard interruptions.isEmpty else {
                throw DiagnosticsError(
                    "memory qualification was interrupted (\(interruptions.count) event(s))"
                )
            }
            failureCode = .incompletePlan
            guard takeResults.count == plan.takes.count else {
                throw DiagnosticsError("memory qualification did not complete all planned takes")
            }

            let terminal = MemoryQualificationResult(
                runID: plan.runID,
                label: plan.runID,
                startedAt: startedAt,
                finishedAt: ISO8601DateFormatter().string(from: Date()),
                telemetryMode: "verbose",
                seed: plan.seed,
                streaming: true,
                executableSHA256: executableSHA256(),
                fixtureDigests: fixtureDigests,
                memoryQualification: MemoryQualificationDeclaration(
                    policyID: plan.policyID,
                    modeOrder: plan.modes,
                    variant: plan.variant,
                    length: plan.length,
                    repetitionsPerMode: plan.repetitionsPerMode,
                    expectedTakeCount: plan.takes.count
                ),
                takes: takeResults
            )
            failureCode = .resultWriteFailed
            try writeMemoryQualificationSentinel(terminal, runID: plan.runID)
            logger.info("device-memory PASS runID=\(planRunID, privacy: .public)")
        } catch {
            // Preserve already-written per-generation telemetry and outputs. The
            // allowlisted marker lets the host terminate promptly, while absence of
            // the PASS sentinel keeps history publication fail-closed.
            let code = failureCode.rawValue
            if let environmentRunID {
                let failure = IOSMemoryQualificationFailureStatus(
                    runID: environmentRunID,
                    failedAt: ISO8601DateFormatter().string(from: Date()),
                    failureCode: failureCode,
                    completedTakeCount: completedTakeCount,
                    failedTakeIndex: activeTake?.takeIndex,
                    failedCell: activeTake?.cell
                )
                do {
                    try writeMemoryQualificationFailureMarker(failure, runID: environmentRunID)
                } catch {
                    logger.error(
                        "device-memory failure marker unavailable code=\(code, privacy: .public)"
                    )
                }
            }
            logger.error(
                "device-memory FAIL code=\(code, privacy: .public) completed=\(completedTakeCount)/9"
            )
        }
    }

    @MainActor
    private static func buildPayload(
        spec: Spec,
        engine: TTSEngineStore
    ) async throws -> GenerationRequest.Payload {
        switch spec.mode {
        case .custom:
            let speakerID = trimmedEnvironmentValue(customSpeakerEnvKey)
                ?? ModelDescriptor.defaultSpeaker
            guard speakerID.unicodeScalars.allSatisfy({
                CharacterSet.lowercaseLetters.contains($0)
                    || CharacterSet.decimalDigits.contains($0)
                    || $0 == "_"
            }), speakerID.count <= 32 else {
                throw DiagnosticsError("\(customSpeakerEnvKey) contains an invalid speaker identifier")
            }
            return .custom(
                speakerID: speakerID,
                deliveryStyle: nil
            )
        case .design:
            let instruction = trimmedEnvironmentValue(designInstructionEnvKey)
                ?? defaultVoiceBrief
            guard instruction.count <= 240 else {
                throw DiagnosticsError("\(designInstructionEnvKey) exceeds 240 characters")
            }
            let delivery = trimmedEnvironmentValue(designDeliveryEnvKey)
            guard delivery == nil || delivery!.count <= 320 else {
                throw DiagnosticsError("\(designDeliveryEnvKey) exceeds 320 characters")
            }
            return .design(
                voiceDescription: instruction,
                deliveryStyle: delivery
            )
        case .clone:
            guard let requestedVoiceID = trimmedEnvironmentValue(cloneVoiceIDEnvKey) else {
                throw DiagnosticsError(
                    "clone diagnostics require \(cloneVoiceIDEnvKey) to identify an exact saved voice"
                )
            }
            let voices = try await engine.listPreparedVoices()
            guard let voice = voices.first(where: { $0.id == requestedVoiceID }) else {
                // Saved voice IDs are the user's voice names, which the pullable
                // sentinel must not carry (AUD-08); the count stays actionable.
                throw DiagnosticsError(
                    "the saved clone voice named by \(cloneVoiceIDEnvKey) was not found"
                    + (voices.isEmpty ? "; no saved voices are installed" : "; \(voices.count) saved voice(s) are installed")
                )
            }
            // An ID alone can name a re-enrolled voice. Check both parts of
            // the benchmark fixture before starting a measured request.
            let audioOnly = RuntimeDebugGate.value(for: "QVOICE_IOS_CLONE_AUDIO_ONLY")
            guard audioOnly == nil || audioOnly == "1" else {
                throw DiagnosticsError("invalid Clone conditioning choice")
            }
            if audioOnly != nil
                || trimmedEnvironmentValue(expectedCloneAudioSHA256EnvironmentKey) != nil
                || trimmedEnvironmentValue(expectedCloneTranscriptSHA256EnvironmentKey) != nil {
                guard let audio = validatedSHA256EnvironmentValue(expectedCloneAudioSHA256EnvironmentKey),
                      let text = validatedSHA256EnvironmentValue(expectedCloneTranscriptSHA256EnvironmentKey),
                      let transcript = try voice.loadTranscript(), !transcript.isEmpty,
                      try sha256Hex(for: URL(fileURLWithPath: voice.audioPath)) == audio,
                      sha256Hex(forText: transcript) == text else {
                    throw DiagnosticsError("the saved clone fixture does not match the measured inputs")
                }
            }
            return .clone(
                reference: CloneReference(
                    audioPath: voice.audioPath,
                    transcript: nil,
                    preparedVoiceID: voice.id,
                    ignoresStoredTranscript: audioOnly != nil
                )
            )
        }
    }

    private static func trimmedEnvironmentValue(_ key: String) -> String? {
        guard let raw = ProcessInfo.processInfo.environment[key]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private static func diagnosticsSeed() throws -> UInt64? {
        guard let raw = trimmedEnvironmentValue(seedEnvKey) else { return nil }
        guard let seed = UInt64(raw) else {
            throw DiagnosticsError("\(seedEnvKey) must be an unsigned 64-bit integer")
        }
        return seed
    }

    /// Every take samples as Expressive (RF-58); a cohort that asks for another
    /// variation fails instead of running as something it did not ask for.
    private static func validateDiagnosticsVariation() throws {
        guard let raw = trimmedEnvironmentValue(variationEnvKey) else { return }
        guard Qwen3SamplingVariation(rawValue: raw.lowercased()) == .expressive else {
            throw DiagnosticsError("\(variationEnvKey) must be expressive (RF-58)")
        }
    }

    private static func diagnosticsWarmTakes() throws -> Int? {
        guard let raw = trimmedEnvironmentValue(warmTakesEnvKey) else { return nil }
        if raw == "endurance40" { return 40 }
        guard let count = Int(raw), (0...8).contains(count) else {
            throw DiagnosticsError("\(warmTakesEnvKey) must be 0 to 8 or the dedicated endurance40 selection")
        }
        return count
    }

    private static func diagnosticsLengthBucket(characters: Int) -> String {
        if characters < 70 { return "short" }
        if characters >= 140 { return "long" }
        return "medium"
    }

    private static func executableSHA256() -> String? {
        guard let url = Bundle.main.executableURL else { return nil }
        return try? sha256File(at: url)
    }

    private static func languageHintSource(for requestedHint: String?) -> String {
        guard let requestedHint,
              Qwen3SupportedLanguage.normalized(requestedHint) != .auto else {
            return "auto"
        }
        return "explicit"
    }

    private static func digest<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        return SHA256.hash(data: data).map { unsafe String(format: "%02x", $0) }.joined()
    }

    /// Privacy-safe identity for the exact non-text fixture used by a diagnostic
    /// generation. The sentinel exposes only the digest—never the App Group path,
    /// saved-voice name, transcript, or design description.
    private static func fixtureDigest(for payload: GenerationRequest.Payload) throws -> String? {
        switch payload {
        case .custom:
            return nil
        case .design(let voiceDescription, _):
            return SHA256.hash(data: Data(voiceDescription.utf8))
                .map { unsafe String(format: "%02x", $0) }
                .joined()
        case .clone(let reference):
            let url = URL(fileURLWithPath: reference.audioPath)
            guard let stream = InputStream(url: url) else {
                throw DiagnosticsError("could not open the resolved clone reference for identity hashing")
            }
            stream.open()
            defer { stream.close() }
            var hasher = SHA256()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while stream.hasBytesAvailable {
                let count = unsafe stream.read(&buffer, maxLength: buffer.count)
                if count < 0 {
                    throw stream.streamError
                        ?? DiagnosticsError("could not read the resolved clone reference for identity hashing")
                }
                if count == 0 { break }
                hasher.update(data: Data(buffer[..<count]))
            }
            return hasher.finalize().map { unsafe String(format: "%02x", $0) }.joined()
        }
    }

    private static var shouldVerifyOutput: Bool {
        ProcessInfo.processInfo.environment[verifyOutputEnvKey] == "1"
    }

    private static func resolvedLanguageHint(for rawHint: String) -> Qwen3SupportedLanguage? {
        let normalized = Qwen3SupportedLanguage.normalized(rawHint)
        return normalized == .auto ? nil : normalized
    }

    // MARK: - Paths & sentinel

    private static func requireQualificationTelemetry(
        generationID: UUID,
        expectedMode: GenerationMode,
        expectedModelID: String,
        expectedCell: String,
        expectedTakeIndex: Int
    ) throws -> GenerationTelemetryRecord {
        let engineDirectory = AppPaths.appSupportDir
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent("engine", isDirectory: true)
        let rowsURL = engineDirectory.appendingPathComponent("generations.jsonl", isDirectory: false)
        guard FileManager.default.fileExists(atPath: rowsURL.path),
              let rows = try? IOSPullableDiagnosticsMirror.generationRows(at: rowsURL, generationID: generationID)
        else {
            throw QualificationTelemetryValidationError.telemetryUnavailable
        }
        let decoder = JSONDecoder()
        guard rows.count == 1, let data = rows.first,
              let row = try? decoder.decode(GenerationTelemetryRecord.self, from: data),
              row.generationID == generationID.uuidString else {
            throw QualificationTelemetryValidationError.rowCountInvalid
        }
        guard row.schemaVersion >= 8,
              row.mode == expectedMode.rawValue,
              row.modelID == expectedModelID,
              row.usedStreaming == true else {
            throw QualificationTelemetryValidationError.identityInvalid
        }
        let acceptedFinishReasons = Set(["eos", "max_tokens", "maxTokens", "completed"])
        guard row.finishReason.map(acceptedFinishReasons.contains) == true else {
            throw QualificationTelemetryValidationError.finishInvalid
        }
        guard row.notes["benchRunID"] == trimmedEnvironmentValue(runIDKey),
              row.notes["benchCell"] == expectedCell,
              row.notes["benchTakeIndex"] == String(expectedTakeIndex) else {
            throw QualificationTelemetryValidationError.runIdentityInvalid
        }
        guard row.outputMetrics?.readableWAV == true,
              row.outputMetrics?.atomicallyPublished == true,
              let audioQC = row.audioQC,
              audioQC.verdict != .fail,
              audioQC.instabilityVerdict != .fail,
              audioQC.writtenOutputVerdict != .fail else {
            throw QualificationTelemetryValidationError.outputInvalid
        }
        guard let summary = row.summary,
              let coverage = summary.captureCoverage,
              coverage.totalSampleCount == summary.sampleCount,
              coverage.memoryCoverageRatio >= 1.0,
              coverage.processResourceCaptureSucceeded,
              let boundaries = summary.boundaryCoverage,
              boundaries.missingBoundaryNames.isEmpty,
              summary.memoryAtStart != nil,
              summary.memoryAtEnd != nil,
              summary.memoryAtPeakPhysFootprint != nil,
              let memoryMetrics = row.memoryMetrics,
              memoryMetrics.captureCoverage == coverage,
              memoryMetrics.boundaryCoverage == boundaries,
              memoryMetrics.mlxStageCount > 0 else {
            throw QualificationTelemetryValidationError.memoryEvidenceIncomplete
        }

        let samplesURL = engineDirectory.appendingPathComponent(
            "samples-\(generationID.uuidString).jsonl",
            isDirectory: false
        )
        guard let samplesText = try? String(contentsOf: samplesURL, encoding: .utf8) else {
            throw QualificationTelemetryValidationError.sampleSidecarUnavailable
        }
        let sampleLines = samplesText.split(separator: "\n")
        let samples: [TelemetrySample]
        do {
            samples = try sampleLines.map { line in
                guard let data = line.data(using: .utf8) else {
                    throw QualificationTelemetryValidationError.sampleSidecarInvalid
                }
                return try decoder.decode(TelemetrySample.self, from: data)
            }
        } catch let validationError as QualificationTelemetryValidationError {
            throw validationError
        } catch {
            throw QualificationTelemetryValidationError.sampleSidecarInvalid
        }
        guard samples.count == summary.sampleCount,
              samples.first?.kind == .start,
              samples.last?.kind == .stop else {
            throw QualificationTelemetryValidationError.sampleSidecarInvalid
        }
        let observedBoundaries = Set(samples.compactMap(\.boundary))
        guard observedBoundaries.contains("first_chunk"),
              observedBoundaries.contains("final_audio_materialized") else {
            throw QualificationTelemetryValidationError.boundaryIncomplete
        }
        return row
    }

    private enum QualificationTelemetryValidationError: LocalizedError {
        case telemetryUnavailable
        case rowCountInvalid
        case identityInvalid
        case finishInvalid
        case runIdentityInvalid
        case outputInvalid
        case memoryEvidenceIncomplete
        case sampleSidecarUnavailable
        case sampleSidecarInvalid
        case boundaryIncomplete

        var failureCode: IOSMemoryQualificationFailureCode {
            switch self {
            case .telemetryUnavailable: .telemetryUnavailable
            case .rowCountInvalid: .telemetryRowCountInvalid
            case .identityInvalid: .telemetryIdentityInvalid
            case .finishInvalid: .telemetryFinishInvalid
            case .runIdentityInvalid: .telemetryRunIdentityInvalid
            case .outputInvalid: .telemetryOutputInvalid
            case .memoryEvidenceIncomplete: .telemetryMemoryEvidenceIncomplete
            case .sampleSidecarUnavailable: .telemetrySampleSidecarUnavailable
            case .sampleSidecarInvalid: .telemetrySampleSidecarInvalid
            case .boundaryIncomplete: .telemetryBoundaryIncomplete
            }
        }

        var errorDescription: String? {
            switch self {
            case .telemetryUnavailable:
                "memory qualification engine telemetry is unavailable"
            case .rowCountInvalid:
                "memory qualification expected exactly one engine telemetry row"
            case .identityInvalid:
                "memory qualification engine telemetry identity is incomplete"
            case .finishInvalid:
                "memory qualification generation did not finish successfully"
            case .runIdentityInvalid:
                "memory qualification telemetry lost ordered run/take identity"
            case .outputInvalid:
                "memory qualification output or audio QC proof failed"
            case .memoryEvidenceIncomplete:
                "memory qualification summary lacks complete v8 memory evidence"
            case .sampleSidecarUnavailable:
                "memory qualification verbose sample sidecar is unavailable"
            case .sampleSidecarInvalid:
                "memory qualification sample sidecar count, lifetime, or encoding is invalid"
            case .boundaryIncomplete:
                "memory qualification streaming/output boundaries are incomplete"
            }
        }
    }

    private static func qualificationEnvironment(
        from summary: TelemetrySummary?
    ) -> MemoryQualificationTakeEnvironment {
        if let environment = summary?.runEnvironment {
            return MemoryQualificationTakeEnvironment(
                loadAverage1Minute: environment.loadAverage1Minute,
                freeStorageBytes: environment.freeStorageBytes,
                uptimeSeconds: environment.uptimeSeconds,
                lowPowerModeEnabled: environment.lowPowerModeEnabled,
                thermalState: environment.thermalState
            )
        }
        let processInfo = ProcessInfo.processInfo
        return MemoryQualificationTakeEnvironment(
            loadAverage1Minute: nil,
            freeStorageBytes: nil,
            uptimeSeconds: processInfo.systemUptime,
            lowPowerModeEnabled: processInfo.isLowPowerModeEnabled,
            thermalState: thermalStateLabel(processInfo.thermalState)
        )
    }

    private static func thermalStateLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    #if QVOICE_DEVICE_DIAGNOSTICS
    private static func cloneConditioningScratchDirectory() -> URL {
        AppPaths.appSupportDir
            .appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("clone-conditioning-acceptance", isDirectory: true)
    }

    private static func validatedSHA256EnvironmentValue(_ key: String) -> String? {
        guard let value = trimmedEnvironmentValue(key), value.count == 64,
              value.unicodeScalars.allSatisfy({ scalar in
                  CharacterSet(charactersIn: "0123456789abcdef").contains(scalar)
              }) else {
            return nil
        }
        return value
    }

    private static func sha256Hex(forText text: String) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { unsafe String(format: "%02x", $0) }
            .joined()
    }

    private static func makeCloneConditioningOutputPath(
        scratchDirectory: URL,
        outputFileName: String
    ) -> String {
        let directory = scratchDirectory.appendingPathComponent("outputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(outputFileName, isDirectory: false).path
    }
    #endif

    private static func makeQualificationOutputPath(
        runID: String,
        model: ModelDescriptor,
        outputFileName: String
    ) -> String {
        let directory = AppPaths.outputsDir
            .appendingPathComponent(model.outputSubfolder, isDirectory: true)
            .appendingPathComponent("memory-qualification", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(outputFileName, isDirectory: false).path
    }

    @discardableResult
    private static func mirrorQualificationOutput(
        _ source: URL,
        runID: String,
        outputFileName: String
    ) throws -> URL {
        guard let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else {
            throw DiagnosticsError("pullable diagnostics directory is unavailable")
        }
        let destination = pullableRoot
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent("outputs", isDirectory: true)
            .appendingPathComponent(outputFileName, isDirectory: false)
        try copyAtomically(source, to: destination)
        return destination
    }

    private static func writeMemoryQualificationSentinel(
        _ record: MemoryQualificationResult,
        runID: String
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        let relativeName = "memory-qualification-result.json"

        let appGroupURL = AppPaths.appSupportDir
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(relativeName, isDirectory: false)
        try FileManager.default.createDirectory(
            at: appGroupURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: appGroupURL, options: .atomic)

        guard let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else {
            throw DiagnosticsError("pullable diagnostics directory is unavailable")
        }
        let pullableURL = pullableRoot
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(relativeName, isDirectory: false)
        try FileManager.default.createDirectory(
            at: pullableURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // This is deliberately the final write observed by the shell poller.
        try data.write(to: pullableURL, options: .atomic)
    }

    private static func writeMemoryQualificationFailureMarker(
        _ record: IOSMemoryQualificationFailureStatus,
        runID: String
    ) throws {
        try record.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        guard data.count <= IOSMemoryQualificationFailureStatus.maximumEncodedBytes else {
            throw DiagnosticsError("memory qualification failure marker exceeded its bound")
        }
        let relativeName = "memory-qualification-failure.json"

        let appGroupURL = AppPaths.appSupportDir
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(relativeName, isDirectory: false)
        try FileManager.default.createDirectory(
            at: appGroupURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: appGroupURL, options: .atomic)

        guard let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else {
            throw DiagnosticsError("pullable diagnostics directory is unavailable")
        }
        let pullableURL = pullableRoot
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(relativeName, isDirectory: false)
        try FileManager.default.createDirectory(
            at: pullableURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // This terminal marker is written only on failure and can never be
        // mistaken for the successful result file by the host.
        try data.write(to: pullableURL, options: .atomic)
    }

    #if QVOICE_DEVICE_DIAGNOSTICS
    private static func writeCloneConditioningResult(
        _ record: CloneConditioningAcceptanceResult,
        runID: String
    ) throws {
        try writeCloneConditioningRecord(
            record,
            relativeName: "clone-conditioning-result.json",
            runID: runID,
            maximumEncodedBytes: 256 * 1024
        )
    }

    private static func writeCloneConditioningFailure(
        _ record: CloneConditioningAcceptanceFailure,
        runID: String
    ) throws {
        try writeCloneConditioningRecord(
            record,
            relativeName: "clone-conditioning-failure.json",
            runID: runID,
            maximumEncodedBytes: 4096
        )
    }

    private static func writeCloneConditioningRecord<T: Encodable>(
        _ record: T,
        relativeName: String,
        runID: String,
        maximumEncodedBytes: Int
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        guard data.count <= maximumEncodedBytes else {
            throw DiagnosticsError("clone-conditioning terminal record exceeded its size bound")
        }
        let destinations: [URL] = [
            AppPaths.appSupportDir
                .appendingPathComponent("diagnostics", isDirectory: true)
                .appendingPathComponent(runID, isDirectory: true)
                .appendingPathComponent(relativeName, isDirectory: false),
            IOSPullableDiagnosticsMirror.pullableRoot?
                .appendingPathComponent(runID, isDirectory: true)
                .appendingPathComponent(relativeName, isDirectory: false),
        ].compactMap { $0 }
        guard destinations.count == 2 else {
            throw DiagnosticsError("pullable diagnostics directory is unavailable")
        }
        for destination in destinations {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: destination, options: .atomic)
        }
    }
    #endif

    private static func makeOutputEvidence(
        for url: URL,
        artifactRelativePath: String = "output.wav"
    ) throws -> OutputEvidence {
        let file = try AVAudioFile(forReading: url)
        let frameCount = Int64(file.length)
        let sampleRate = file.fileFormat.sampleRate
        let channelCount = Int(file.fileFormat.channelCount)
        guard frameCount > 0, sampleRate > 0, channelCount > 0 else {
            throw DiagnosticsError("generated WAV has invalid sample metadata")
        }
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let fileSize = values.fileSize, fileSize > 0 else {
            throw DiagnosticsError("generated WAV has no readable file size")
        }
        return OutputEvidence(
            artifactRelativePath: artifactRelativePath,
            sha256: try sha256Hex(for: url),
            byteCount: Int64(fileSize),
            durationSeconds: Double(frameCount) / sampleRate,
            sampleRate: sampleRate,
            channelCount: channelCount,
            frameCount: frameCount
        )
    }

    private static func sha256Hex(for url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { unsafe String(format: "%02x", $0) }.joined()
    }

    private static func mirrorOutputToPullableDiagnostics(_ source: URL, runID: String) throws {
        guard let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else {
            throw DiagnosticsError("pullable diagnostics directory is unavailable")
        }
        try copyAtomically(
            source,
            to: pullableRoot.appendingPathComponent(runID, isDirectory: true)
                .appendingPathComponent("output.wav", isDirectory: false)
        )
    }

    private static func copyAtomically(_ source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".output-\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: temporary) }
        try fileManager.copyItem(at: source, to: temporary)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: temporary, to: destination)
    }

    private static func makeOutputPath(runID: String, model: ModelDescriptor) -> String {
        let dir = AppPaths.outputsDir
            .appendingPathComponent(model.outputSubfolder, isDirectory: true)
            .appendingPathComponent("device-diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(runID).wav", isDirectory: false).path
    }

    private static func writeSpeechAssetSentinel(
        _ record: SpeechAssetBootstrapResult,
        runID: String
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(record) else {
            logger.error("speech-assets could not encode completion evidence")
            return
        }
        let fileName = "speech-assets-done.json"
        let appGroupURL = AppPaths.appSupportDir
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
        writeData(data, to: appGroupURL, label: "speech assets (app-group)")

        guard let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else { return }
        let pullableURL = pullableRoot
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
        // This is the final write observed by the host poller.
        writeData(data, to: pullableURL, label: "speech assets (pullable)")
    }

    #if QVOICE_DEVICE_DIAGNOSTICS
    private struct VoiceReliabilityExportSpec: Decodable {
        struct Reference: Decodable {
            let alias: String
            let audioSHA256: String
        }

        let schemaVersion: Int
        let references: [Reference]
    }

    private struct VoiceReliabilityExportReference: Encodable {
        let alias: String
        var found: Bool
        var voiceID: String?
        var referenceAudioDigest: String?
        var audioRelativePath: String?
        var transcriptDigest: String?
        var transcriptRelativePath: String?
        var storedReferenceLanguage: String?
        var storedTranscriptSource: String?
        var failureCode: String?
    }

    private struct VoiceReliabilityExportResult: Encodable {
        let schemaVersion: Int
        let runID: String
        let startedAt: String
        var finishedAt: String?
        var status: String
        var references: [VoiceReliabilityExportReference]
        var failureCode: String?
    }

    /// Copies only references selected by an already-observed audio digest. The export lives in
    /// the pullable diagnostics cache, never the shared saved-voice store, and its JSON deliberately
    /// contains no voice name, transcript text, or absolute path.
    private static func runVoiceReliabilityExport(
        rawSpec: String,
        engine: TTSEngineStore
    ) async {
        let runID = safeRunID(from: trimmedEnvironmentValue(runIDKey))
            ?? "ios-voice-reliability-export"
        var result = VoiceReliabilityExportResult(
            schemaVersion: 1,
            runID: runID,
            startedAt: ISO8601DateFormatter().string(from: Date()),
            status: "failed",
            references: []
        )
        defer {
            result.finishedAt = ISO8601DateFormatter().string(from: Date())
            writeVoiceReliabilityExportResult(result, runID: runID)
        }

        guard let data = rawSpec.data(using: .utf8),
              let spec = try? JSONDecoder().decode(VoiceReliabilityExportSpec.self, from: data),
              spec.schemaVersion == 1,
              (1 ... 4).contains(spec.references.count),
              Set(spec.references.map(\.alias)).count == spec.references.count,
              Set(spec.references.map(\.audioSHA256)).count == spec.references.count,
              spec.references.allSatisfy({ reference in
                  safeRunID(from: reference.alias) == reference.alias
                      && isSHA256(reference.audioSHA256)
              }),
              let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else {
            result.failureCode = "invalid-spec"
            return
        }

        let runRoot = pullableRoot.appendingPathComponent(runID, isDirectory: true)
        let exportRoot = runRoot.appendingPathComponent("private-export", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: exportRoot.path) else {
            result.failureCode = "export-root-exists"
            return
        }

        do {
            let voices = try await engine.listPreparedVoices()
            var candidates: [(voice: Voice, digest: String)] = []
            for voice in voices {
                if let digest = try? sha256File(at: voice.audioURL) {
                    candidates.append((voice, digest))
                }
            }
            try FileManager.default.createDirectory(
                at: exportRoot,
                withIntermediateDirectories: true
            )
            try Data("voice-reliability-private-export-v1\n".utf8).write(
                to: exportRoot.appendingPathComponent("export.marker"),
                options: .atomic
            )

            for reference in spec.references {
                let matches = candidates.filter { $0.digest == reference.audioSHA256 }
                guard matches.count == 1, let match = matches.first else {
                    result.references.append(VoiceReliabilityExportReference(
                        alias: reference.alias,
                        found: false,
                        failureCode: matches.isEmpty
                            ? "saved-voice-not-found"
                            : "saved-voice-digest-ambiguous"
                    ))
                    continue
                }
                let aliasRoot = exportRoot.appendingPathComponent(
                    reference.alias,
                    isDirectory: true
                )
                try FileManager.default.createDirectory(
                    at: aliasRoot,
                    withIntermediateDirectories: true
                )
                let audioName = "reference-\(reference.audioSHA256).wav"
                let audioURL = aliasRoot.appendingPathComponent(audioName, isDirectory: false)
                try copyFileAtomically(from: match.voice.audioURL, to: audioURL)
                guard try sha256File(at: audioURL) == reference.audioSHA256 else {
                    throw DiagnosticsError("exported reference digest mismatch")
                }

                let transcript = try? match.voice.loadTranscript()
                let normalizedTranscript = transcript?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let transcriptDigest = normalizedTranscript.flatMap { value in
                    value.isEmpty ? nil : sha256Text(value)
                }
                var transcriptRelativePath: String?
                if let normalizedTranscript,
                   !normalizedTranscript.isEmpty,
                   let transcriptDigest {
                    let transcriptName = "transcript-\(transcriptDigest).txt"
                    let transcriptURL = aliasRoot.appendingPathComponent(
                        transcriptName,
                        isDirectory: false
                    )
                    try Data((normalizedTranscript + "\n").utf8).write(
                        to: transcriptURL,
                        options: .atomic
                    )
                    transcriptRelativePath = "private-export/\(reference.alias)/\(transcriptName)"
                }
                result.references.append(VoiceReliabilityExportReference(
                    alias: reference.alias,
                    found: true,
                    voiceID: match.voice.id,
                    referenceAudioDigest: reference.audioSHA256,
                    audioRelativePath: "private-export/\(reference.alias)/\(audioName)",
                    transcriptDigest: transcriptDigest,
                    transcriptRelativePath: transcriptRelativePath,
                    storedReferenceLanguage: match.voice.enrollmentMetadata?
                        .referenceLanguage?.rawValue,
                    storedTranscriptSource: match.voice.enrollmentMetadata?
                        .transcriptSource.rawValue,
                    failureCode: nil
                ))
            }
            result.status = result.references.count == spec.references.count
                && result.references.allSatisfy(\.found)
                ? "pass"
                : "partial"
        } catch {
            result.failureCode = "private-export-failed"
        }
    }

    private static func copyFileAtomically(from source: URL, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: source, to: temporary)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { scalar in
            CharacterSet(charactersIn: "0123456789abcdef").contains(scalar)
        }
    }

    private static func writeVoiceReliabilityExportResult(
        _ record: VoiceReliabilityExportResult,
        runID: String
    ) {
        guard let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(record) else { return }
        let url = pullableRoot
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(
                "voice-reliability-private-export-done.json",
                isDirectory: false
            )
        writeData(data, to: url, label: "voice reliability private export")
    }

    private static func runVoiceReliabilityExportCleanup(exportRunID: String) {
        guard let runID = safeRunID(from: exportRunID),
              runID == exportRunID,
              let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else { return }
        let target = pullableRoot.appendingPathComponent(runID, isDirectory: true)
        let marker = target
            .appendingPathComponent("private-export", isDirectory: true)
            .appendingPathComponent("export.marker", isDirectory: false)
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        try? FileManager.default.removeItem(at: target)
        let cleanupRunID = String((runID + "-cleanup").prefix(120))
        let cleanupURL = pullableRoot
            .appendingPathComponent(cleanupRunID, isDirectory: true)
            .appendingPathComponent(
                "voice-reliability-private-export-cleanup-done.json",
                isDirectory: false
            )
        let body = [
            "schemaVersion": 1,
            "runID": runID,
            "status": FileManager.default.fileExists(atPath: target.path)
                ? "failed"
                : "pass",
        ] as [String: Any]
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(
                  withJSONObject: body,
                  options: [.prettyPrinted, .sortedKeys]
              ) else { return }
        writeData(data, to: cleanupURL, label: "voice reliability private export cleanup")
    }

    private struct VoiceReliabilityTranscriptionSpec: Decodable {
        struct Reference: Decodable {
            let alias: String
            let voiceID: String
        }

        let schemaVersion: Int
        let references: [Reference]
    }

    private struct VoiceReliabilityTranscriptionReference: Encodable {
        let alias: String
        var found: Bool
        var referenceAudioDigest: String?
        var hasStoredTranscript: Bool?
        var storedTranscriptDigest: String?
        var storedReferenceLanguage: String?
        var storedTranscriptSource: String?
        var storedAutomaticTranscriptionOutcome: String?
        var qualityWarnings: [String]?
        var automaticTranscription: VoiceClipTranscriber.EnrollmentEvidence?
        var failureCode: String?
    }

    private struct VoiceReliabilityTranscriptionResult: Encodable {
        let schemaVersion: Int
        let runID: String
        let startedAt: String
        var finishedAt: String?
        var status: String
        var references: [VoiceReliabilityTranscriptionReference]
        var failureCode: String?
    }

    private static func runVoiceReliabilityTranscription(
        rawSpec: String,
        engine: TTSEngineStore
    ) async {
        let runID = safeRunID(from: trimmedEnvironmentValue(runIDKey))
            ?? "ios-voice-reliability-transcription"
        var result = VoiceReliabilityTranscriptionResult(
            schemaVersion: 1,
            runID: runID,
            startedAt: ISO8601DateFormatter().string(from: Date()),
            status: "failed",
            references: []
        )
        defer {
            result.finishedAt = ISO8601DateFormatter().string(from: Date())
            writeVoiceReliabilityTranscriptionSentinel(result, runID: runID)
        }

        guard let data = rawSpec.data(using: .utf8),
              let spec = try? JSONDecoder().decode(
                  VoiceReliabilityTranscriptionSpec.self,
                  from: data
              ),
              spec.schemaVersion == 1,
              (1 ... 4).contains(spec.references.count),
              Set(spec.references.map(\.alias)).count == spec.references.count,
              spec.references.allSatisfy({ reference in
                  safeRunID(from: reference.alias) == reference.alias
                      && !reference.voiceID.trimmingCharacters(
                          in: .whitespacesAndNewlines
                      ).isEmpty
              }) else {
            result.failureCode = "invalid-spec"
            return
        }

        do {
            let voices = try await engine.listPreparedVoices()
            let voicesByID = Dictionary(uniqueKeysWithValues: voices.map { ($0.id, $0) })
            for reference in spec.references {
                guard let voice = voicesByID[reference.voiceID] else {
                    result.references.append(VoiceReliabilityTranscriptionReference(
                        alias: reference.alias,
                        found: false,
                        failureCode: "saved-voice-not-found"
                    ))
                    continue
                }
                let storedTranscript = try? voice.loadTranscript()
                let automatic = await VoiceClipTranscriber.enrollmentResult(url: voice.audioURL)
                result.references.append(VoiceReliabilityTranscriptionReference(
                    alias: reference.alias,
                    found: true,
                    referenceAudioDigest: try sha256File(at: voice.audioURL),
                    hasStoredTranscript: voice.hasTranscript,
                    storedTranscriptDigest: storedTranscript.map { sha256Text($0) },
                    storedReferenceLanguage: voice.enrollmentMetadata?.referenceLanguage?.rawValue,
                    storedTranscriptSource: voice.enrollmentMetadata?.transcriptSource.rawValue,
                    storedAutomaticTranscriptionOutcome: voice.enrollmentMetadata?
                        .automaticTranscriptionOutcome,
                    qualityWarnings: voice.qualityWarnings,
                    automaticTranscription: automatic.evidence,
                    failureCode: nil
                ))
            }
            result.status = result.references.allSatisfy(\.found) ? "pass" : "partial"
        } catch {
            result.failureCode = "prepared-voice-enumeration-failed"
        }
    }

    private static func sha256Text(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { unsafe String(format: "%02x", $0) }
            .joined()
    }

    private static func writeVoiceReliabilityTranscriptionSentinel(
        _ record: VoiceReliabilityTranscriptionResult,
        runID: String
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(record) else { return }
        let fileName = "voice-reliability-transcription-done.json"
        let appGroupURL = AppPaths.appSupportDir
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
        writeData(data, to: appGroupURL, label: "voice reliability transcription (app-group)")
        guard let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else { return }
        let pullableURL = pullableRoot
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
        writeData(data, to: pullableURL, label: "voice reliability transcription (pullable)")
    }
    #endif

    private static func sha256File(at url: URL) throws -> String {
        guard let stream = InputStream(url: url) else {
            throw DiagnosticsError("file is unreadable")
        }
        stream.open()
        defer { stream.close() }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let count = unsafe stream.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                throw stream.streamError ?? DiagnosticsError("file read failed")
            }
            if count == 0 { break }
            hasher.update(data: Data(buffer[..<count]))
        }
        return hasher.finalize().map { unsafe String(format: "%02x", $0) }.joined()
    }

    private static func writeSentinel(_ record: SentinelRecord, runID: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = (try? encoder.encode(record)) ?? Data()

        // 1) Canonical: the App-Group diagnostics dir, where the engine also writes its
        //    telemetry (`diagnostics/engine/generations.jsonl`).
        let groupRunDir = AppPaths.appSupportDir
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
        writeData(data, to: groupRunDir.appendingPathComponent("device-diagnostics-done.json", isDirectory: false),
                  label: "sentinel (app-group)")

        // 2) Pullable mirror in the app's OWN container. devicectl `copy from
        //    --domain-type appDataContainer` CAN pull this, but it CANNOT pull the
        //    App-Group container (confirmed: any source there fails with a bogus
        //    "File paths cannot contain '..'"). scripts/ios_device.sh pulls
        //    `Library/Caches/Vocello/diagnostics` from appDataContainer, so the bench
        //    needs the sentinel + the engine telemetry here too.
        guard let pullableRoot = IOSPullableDiagnosticsMirror.pullableRoot else { return }
        // Publish the exact generation telemetry before the pullable sentinel: the
        // sentinel is the completion barrier observed by the shell poller.
        IOSPullableDiagnosticsMirror.syncTerminalTelemetry(
            generationID: record.generationID,
            from: AppPaths.appSupportDir.appendingPathComponent("diagnostics", isDirectory: true),
            into: pullableRoot,
            runID: runID,
            singleTakePassed: record.status == "ok" && record.takes == nil
        )
        writeData(data, to: pullableRoot.appendingPathComponent(runID, isDirectory: true)
                    .appendingPathComponent("device-diagnostics-done.json", isDirectory: false),
                  label: "sentinel (pullable)")
    }

    private static func writeData(_ data: Data, to url: URL, label: String) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            let fileName = url.lastPathComponent
            logger.info("wrote \(label, privacy: .public) file=\(fileName, privacy: .public)")
        } catch {
            let summary = DiagnosticPrivacy.summary(of: error).description
            logger.error("could not write \(label, privacy: .public): \(summary, privacy: .public)")
        }
    }

    /// Mirror `IOSDeviceDiagnosticsRecorder` / `MLXTTSEngine` run-ID sanitization so
    /// the sentinel lands in the same `diagnostics/<runID>/` directory.
    private static func safeRunID(from rawValue: String?) -> String? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        let safe = trimmed.map { character -> Character in
            if character.isLetter || character.isNumber || character == "-" || character == "_" {
                return character
            }
            return "_"
        }
        return String(safe)
    }

    private struct DiagnosticsError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private struct MemoryQualificationTakeEnvironment: Codable {
        let loadAverage1Minute: Double?
        let freeStorageBytes: UInt64?
        let uptimeSeconds: Double
        let lowPowerModeEnabled: Bool
        let thermalState: String
    }

    private struct MemoryQualificationTakeResult: Codable {
        let takeIndex: Int
        let generationID: String
        let cell: String
        let mode: String
        let modelID: String
        let variant: String
        let length: String
        let warmState: String
        let repetition: Int
        let audioSeconds: Double
        let wallSeconds: Double
        let firstChunkMS: Double?
        let outputFileName: String
        let environment: MemoryQualificationTakeEnvironment
    }

    private struct MemoryQualificationDeclaration: Codable {
        let policyID: String
        let modeOrder: [String]
        let variant: String
        let length: String
        let repetitionsPerMode: Int
        let expectedTakeCount: Int
    }

    private struct MemoryQualificationResult: Codable {
        var schemaVersion = 1
        var status = "pass"
        let runID: String
        let label: String
        let startedAt: String
        let finishedAt: String
        let telemetryMode: String
        let seed: UInt64
        let streaming: Bool
        let executableSHA256: String?
        let fixtureDigests: [String: String]
        let memoryQualification: MemoryQualificationDeclaration
        let takes: [MemoryQualificationTakeResult]
    }

    #if QVOICE_DEVICE_DIAGNOSTICS
    private struct CloneConditioningAcceptancePlan {
        let takeIndex: Int
        let cell: String
        let expectedConditioningMode: String
        let expectedTranscriptMode: String
        let expectedArtifactScope: String
        let expectedTranscriptBacked: Bool
        let expectedXVectorOnly: Bool
        let reference: CloneReference
    }

    private struct CloneConditioningAcceptanceTakeResult: Codable {
        let takeIndex: Int
        let generationID: String
        let cell: String
        let mode: String
        let modelID: String
        let conditioningMode: String
        let transcriptMode: String
        let promptArtifactScope: String
        let transcriptBacked: Bool
        let xVectorOnly: Bool
        let supportsXVectorOnlyClone: Bool
        let optimizedHandlerUsed: Bool
        let promptMaterialized: Bool
        let conditioningReused: Bool
        let preparedCloneCacheHit: Bool
        let referenceAudioSHA256: String
        let promptAssemblySHA256: String
        let wallSeconds: Double
        let outputFileName: String
        let outputEvidence: OutputEvidence
        let outputVerification: GenerationOutputVerifier.Result
    }

    private struct CloneConditioningAcceptanceResult: Codable {
        var schemaVersion = 1
        var status = "pass"
        let runID: String
        let startedAt: String
        let finishedAt: String
        let seed: UInt64
        let samplingVariation: String
        let voiceIDDigest: String
        let referenceAudioSHA256: String
        let referenceTranscriptSHA256: String
        let scratchCleanupVerified: Bool
        let takes: [CloneConditioningAcceptanceTakeResult]
    }

    private struct CloneConditioningAcceptanceFailure: Codable {
        var schemaVersion = 1
        var status = "failed"
        let runID: String
        let failedAt: String
        let failureCode: String
        let completedTakeCount: Int
        let expectedTakeCount: Int
        let failedTakeIndex: Int?
    }

    private enum CloneConditioningAcceptanceFailureCode: String {
        case invalidEnvironment = "invalid_environment"
        case runtimeCapabilityUnavailable = "runtime_capability_unavailable"
        case fixtureUnavailable = "fixture_unavailable"
        case fixtureIdentityMismatch = "fixture_identity_mismatch"
        case scratchPreparationFailed = "scratch_preparation_failed"
        case takeIdentityUnavailable = "take_identity_unavailable"
        case generationFailed = "generation_failed"
        case conditioningContractFailed = "conditioning_contract_failed"
        case outputValidationFailed = "output_validation_failed"
        case telemetryValidationFailed = "telemetry_validation_failed"
        case outputMirrorFailed = "output_mirror_failed"
        case interrupted
        case scratchCleanupFailed = "scratch_cleanup_failed"
        case resultWriteFailed = "result_write_failed"
        /// PA-17: the same named reason as fixture enrollment.
        case cloneConsentNotRecorded = "clone-consent-not-recorded"
    }
    #endif

    private struct PreparedSpeechAssetModule {
        let recordIndex: Int
        let resolvedLocale: Locale
        let module: DictationTranscriber
    }

    private enum SpeechAssetFailureCode: String {
        case invalidLocaleList = "invalid_locale_list"
        case unsupportedLocale = "unsupported_locale"
        case installationRequestFailed = "installation_request_failed"
        case downloadFailed = "download_failed"
        case postInstallationVerificationFailed = "post_installation_verification_failed"
        case legacyRecognizerNotReady = "legacy_recognizer_not_ready"
        case unknown
    }

    private struct SpeechAssetBootstrapError: Error {
        let code: SpeechAssetFailureCode

        init(_ code: SpeechAssetFailureCode) {
            self.code = code
        }
    }

    private struct SpeechAssetBootstrapResult: Codable {
        var schemaVersion = 1
        let runID: String
        let startedAt: String
        var finishedAt: String?
        var status = "failed"
        let requestedLocaleIdentifiers: [String]
        var maximumReservedLocales: Int?
        var reservedLocaleCountBefore: Int?
        var reservedLocaleCountAfter: Int?
        var installedLocaleCountBefore: Int?
        var installedLocaleCountAfter: Int?
        var aggregateStatusBefore: String?
        var aggregateStatusAfter: String?
        var installationRequestCreated = false
        var installationAttempted = false
        var assetInventoryReady: Bool?
        var vocelloLegacyReady: Bool?
        var failureCode: String?
        var failureDomain: String?
        var failureCodeValue: Int?
        var locales: [SpeechAssetLocaleResult] = []
    }

    private struct SpeechAssetLocaleResult: Codable {
        let requestedIdentifier: String
        var resolvedIdentifier: String?
        var moduleSelectedIdentifiers: [String] = []
        var statusBefore: String?
        var statusAfter: String?
        var reservedBefore: Bool?
        var reservedAfter: Bool?
        var installedLocalePresentBefore: Bool?
        var installedLocalePresentAfter: Bool?
        var legacyRecognizerIdentifier: String?
        var legacyRecognizerAvailable: Bool?
        var legacySupportsOnDeviceRecognition: Bool?
        var vocelloSelectedLegacyIdentifier: String?
        var vocelloSelectedLegacyAvailable: Bool?
        var vocelloSelectedLegacySupportsOnDeviceRecognition: Bool?
        var vocelloLegacyReady: Bool?
    }

    private struct RepeatProof: Codable {
        let pcmSHA256: String
        let fileSHA256: String
        let frames: Int64
        let thermalState: String
        let lowPower: Bool
    }

    private struct SentinelTakeRecord: Codable {
        let takeIndex: Int
        let generationID: String
        let cell: String
        let mode: String
        let variant: String
        let modelID: String
        let warmState: String
        let length: String
        let durationSeconds: Double
        let wallSeconds: Double
        let realtimeFactor: Double
        let finishReason: String?
        let fixtureDigest: String?
        var repeatProof: RepeatProof?
    }

    private struct SentinelRecord: Codable {
        // `var` (not `let`) for the defaulted fields: a `let` with an initial value is
        // skipped by Codable decode (warning) and, for the device fields, a default
        // expression touching MainActor `UIDevice` would be evaluated in the nonisolated
        // synthesized init (Swift 6 error). So defaults stay literal/`var`, and device/
        // bundle fields are passed in from the @MainActor call site.
        var schemaVersion = 3
        let runID: String
        let generationID: String
        let mode: String
        let variant: String
        let promptCharacters: Int
        let startedAt: String
        var finishedAt: String?
        var status = "error"
        var uiLanguageHint: String?
        var requestedLanguageHint: String
        var languageHintSource: String
        var resolvedLanguageHint: String?
        var resolvedPromptAssemblyDigest: String?
        var promptDigestScope: String?
        var seed: UInt64?
        var samplingVariation: String?
        var preGenerationModelID: String?
        var preGenerationWarmState: String?
        var modelID: String?
        var modelName: String?
        var customSpeakerID: String?
        var fixtureDigest: String?
        var executableSHA256: String?
        var takes: [SentinelTakeRecord]?
        var enduranceSeconds: Double?
        var outputEvidence: OutputEvidence?
        var durationSeconds: Double?
        var wallSeconds: Double?
        var realtimeFactor: Double?
        var finishReason: String?
        var requestReceipt: RequestReceiptObservation?
        var audioQC: AudioQCReport?
        var failureCode: String?
        var failureClassification: String?
        var diagnosticArtifacts: [StartupReliabilityArtifactEvidence]?
        var codecReplay: CodecReplayComparison?
        var error: String?
        var outputVerification: GenerationOutputVerifier.Result?
        /// Typed `languageASR` quality-registry gate derived from
        /// `outputVerification` — per-take evidence for standard/canonical
        /// depth composition (Stage 3), mirroring the prosody sidecar pattern.
        var languageASRGate: GenerationQualityGateResult?
        /// Calls + lifecycle transitions observed during the run (see
        /// `IOSInterruptionRecorder`) — explains doomed runs. Omitted when clean.
        var interruptions: [IOSInterruptionRecorder.Event]?
        let deviceModel: String
        let machineIdentifier: String
        let physicalMemoryBytes: UInt64
        let systemName: String
        let systemVersion: String
        let bundleVersion: String?
        let buildVersion: String?

        mutating func apply(_ evidence: FailureEvidenceCapture) {
            requestReceipt = evidence.requestReceipt
            audioQC = evidence.audioQC
            failureCode = evidence.failureCode
            failureClassification = evidence.failureClassification
            diagnosticArtifacts = evidence.diagnosticArtifacts.isEmpty
                ? nil
                : evidence.diagnosticArtifacts
            codecReplay = evidence.codecReplay
        }
    }

    private struct FailureEvidenceCapture {
        let requestReceipt: RequestReceiptObservation?
        let audioQC: AudioQCReport?
        let failureCode: String?
        let failureClassification: String
        let diagnosticArtifacts: [StartupReliabilityArtifactEvidence]
        let codecReplay: CodecReplayComparison?
    }

    private struct CodecReplayComparison: Codable {
        let status: String
        let failureCode: String?
        let traceSHA256: String
        let ranges: [StartupReliabilityCodecFrameRange]
        let incrementalArtifact: StartupReliabilityArtifactEvidence?
        let incrementalAudioQC: AudioQCReport?
        let fullArtifact: StartupReliabilityArtifactEvidence?
        let fullAudioQC: AudioQCReport?
    }

    /// Privacy-safe mirror of the fully assembled engine receipt. It carries
    /// only model-facing identities, digests, counts, and language decisions;
    /// reference paths, prompts, and transcript text never enter the sentinel.
    private struct RequestReceiptObservation: Codable {
        let schemaVersion: Int?
        let storedLanguageSelection: String?
        let detectedTargetLanguage: String?
        let referenceTranscriptLanguage: String?
        let instructionDigest: String?
        let instructionLanguage: String?
        let modelFacingInstructionLanguage: String?
        let finalModelLanguage: String?
        let languageTokenMode: String?
        let conditioningMode: String?
        let targetTextDigest: String?
        let targetTextCharacters: Int?
        let referenceTranscriptDigest: String?
        let referenceTranscriptCharacters: Int?
        let referenceAudioDigest: String?
        let modelArtifactVersion: String?
        let modelIntegrityManifestDigest: String?
        let speechTokenizerDigest: String?

        init(stringFlags: [String: String]) {
            schemaVersion = stringFlags["request_receipt_schema_version"].flatMap(Int.init)
            storedLanguageSelection = stringFlags["request_receipt_stored_language_selection"]
            detectedTargetLanguage = stringFlags["request_receipt_detected_target_language"]
            referenceTranscriptLanguage = stringFlags[
                "request_receipt_reference_transcript_language"
            ]
            instructionDigest = stringFlags["delivery_instruction_digest"]
            instructionLanguage = stringFlags["delivery_instruction_language"]
            modelFacingInstructionLanguage = stringFlags[
                "request_receipt_model_facing_instruction_language"
            ]
            finalModelLanguage = stringFlags["request_receipt_final_model_language"]
            languageTokenMode = stringFlags["request_receipt_language_token_mode"]
            conditioningMode = stringFlags["request_receipt_conditioning_mode"]
            targetTextDigest = stringFlags["request_receipt_target_text_digest"]
            targetTextCharacters = stringFlags[
                "request_receipt_target_text_characters"
            ].flatMap(Int.init)
            referenceTranscriptDigest = stringFlags[
                "request_receipt_reference_transcript_digest"
            ]
            referenceTranscriptCharacters = stringFlags[
                "request_receipt_reference_transcript_characters"
            ].flatMap(Int.init)
            referenceAudioDigest = stringFlags["request_receipt_reference_audio_digest"]
            modelArtifactVersion = stringFlags["request_receipt_model_artifact_version"]
            modelIntegrityManifestDigest = stringFlags[
                "request_receipt_model_integrity_manifest_digest"
            ]
            speechTokenizerDigest = stringFlags["request_receipt_speech_tokenizer_digest"]
        }

        init(receipt: GenerationRequestReceipt) {
            schemaVersion = receipt.schemaVersion
            storedLanguageSelection = receipt.storedLanguageSelection
            detectedTargetLanguage = receipt.detectedTargetLanguage
            referenceTranscriptLanguage = receipt.referenceTranscriptLanguage
            instructionDigest = receipt.instructionDigest
            instructionLanguage = receipt.instructionLanguage
            modelFacingInstructionLanguage = receipt.modelFacingInstructionLanguage
            finalModelLanguage = receipt.finalModelLanguage
            languageTokenMode = receipt.languageTokenMode
            conditioningMode = receipt.conditioningMode
            targetTextDigest = receipt.normalizedTargetTextDigest
            targetTextCharacters = receipt.normalizedTargetTextCharacters
            referenceTranscriptDigest = receipt.referenceTranscriptDigest
            referenceTranscriptCharacters = receipt.referenceTranscriptCharacters
            referenceAudioDigest = receipt.referenceAudioDigest
            modelArtifactVersion = receipt.modelArtifactVersion
            modelIntegrityManifestDigest = receipt.modelIntegrityManifestDigest
            speechTokenizerDigest = receipt.speechTokenizerDigest
        }
    }

    private struct OutputEvidence: Codable {
        let artifactRelativePath: String
        let sha256: String
        let byteCount: Int64
        let durationSeconds: Double
        let sampleRate: Double
        let channelCount: Int
        let frameCount: Int64
    }
}
#endif
