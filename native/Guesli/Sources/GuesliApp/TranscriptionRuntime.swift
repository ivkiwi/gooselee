import FluidAudio
import Foundation
import GuesliCore

struct SpeechSegment: Sendable {
    let start: Double
    let end: Double
    let text: String
}

struct SpeechTranscriptionResult: Sendable {
    let text: String
    let segments: [SpeechSegment]
}

actor TranscriptionCoordinator {
    typealias DiarizerModelLoader = @Sendable (DiarizerRuntimePolicy) async throws -> DiarizerModels
    typealias VADLoader = @Sendable () async throws -> VadManager
    typealias RequiredBackendLoader = @Sendable (BackendOption) async throws -> Void

    private enum DiarizerLoadWaitOutcome {
        case succeeded
        case failed
        case cancelled
        case timedOut
    }

    private struct DiarizerLoadWaiter {
        let continuation: CheckedContinuation<DiarizerLoadWaitOutcome, Never>
        let timeoutTask: Task<Void, Never>
    }

    private static let defaultDiarizerLoadWaitTimeout: Duration = .seconds(5)
    private static let defaultDiarizerLoadOperationTimeout: Duration = .seconds(300)

    static let explicitlyRoutedBackendIdentifiers: Set<String> = [
        "fluidaudio", "nemotron35", "gigaam_v3", "gigaam_v4", "gigaam_multilingual_v2",
    ]

    private let fluidTranscriber = FluidAudioTranscriber()
    private var _qwen3PostProcessor: Any?
    private let onnxGigaAMTranscriber = ONNXGigaAMTranscriber()
    private let onnxGigaAMV4Transcriber = ONNXGigaAMTranscriber(variant: .v4)
    private let onnxGigaAMMultilingualV2Transcriber = ONNXGigaAMTranscriber(variant: .multilingualV2)
    private var vadManager: VadManager?
    private var diarizerManager: DiarizerManager?
    private var vadLoadTask: Task<Void, Never>?
    private var activeDiarizerLoadID: UUID?
    private var diarizerLoadTask: Task<Void, Never>?
    private var diarizerLoadTimeoutTask: Task<Void, Never>?
    private var didDiarizerLoadTimeOut = false
    private var diarizerLoadWaiters: [UUID: DiarizerLoadWaiter] = [:]
    private let diarizerModelLoader: DiarizerModelLoader
    private let vadLoader: VADLoader
    private let requiredBackendLoader: RequiredBackendLoader?
    private let diarizerLoadOperationTimeout: Duration
    private var activeBackend: String?
    private var parakeetLanguage: ParakeetLanguage = .auto

    private var _nemotron35Transcriber: Any?
    /// Selected Nemotron 3.5 language prompt id (101 = auto). Stored so it survives
    /// lazy (re)creation of the transcriber and is applied whenever it loads.
    private var nemotron35PromptId: Int32 = 101

    @available(macOS 15, *)
    private var nemotron35Transcriber: Nemotron35StreamingTranscriber {
        if _nemotron35Transcriber == nil {
            _nemotron35Transcriber = Nemotron35StreamingTranscriber()
        }
        return _nemotron35Transcriber as! Nemotron35StreamingTranscriber
    }

    /// Loaded accessor for production dictation paths. Preload normally warms the
    /// model, but direct hold-to-talk or early double-tap after relaunch must not
    /// reach the actor while its CoreML models are still unloaded.
    @available(macOS 15, *)
    func getLoadedNemotron35Transcriber(
        progress: ((Double, String?) -> Void)? = nil
    ) async throws -> Nemotron35StreamingTranscriber {
        let transcriber = nemotron35Transcriber
        await transcriber.setPromptId(nemotron35PromptId)
        try await transcriber.loadModels(progress: progress)
        return transcriber
    }

    /// Set the Nemotron 3.5 language prompt id (from app config). Applies to the
    /// live transcriber if it already exists.
    func setNemotron35PromptId(_ id: Int32) async {
        nemotron35PromptId = id
        if #available(macOS 15, *), let t = _nemotron35Transcriber as? Nemotron35StreamingTranscriber {
            await t.setPromptId(id)
        }
    }

    func unloadNemotron35Transcriber() async {
        if #available(macOS 15, *), let transcriber = _nemotron35Transcriber as? Nemotron35StreamingTranscriber {
            await transcriber.shutdown()
        }
    }

    func unloadFluidAudioTranscriber() async {
        await fluidTranscriber.shutdown()
    }

    func setParakeetLanguage(_ language: ParakeetLanguage) {
        parakeetLanguage = language
    }

    func setGigaAMMultilingualLanguage(_ language: GigaAMMultilingualLanguage) async {
        await onnxGigaAMMultilingualV2Transcriber.setLanguage(language)
    }

    private var postProcessorModelURL: URL = PostProcessorOption.defaultOption.modelURL
    private var postProcessorSystemPrompt: String = PostProcessorOption.defaultSystemPrompt
    private var postProcessorModelId: String = PostProcessorOption.defaultOption.id
    private var transcriptCleanupSettings = TranscriptCleanupSettings()
    private var transcriptCleanupWarningHandler: (@MainActor (String?) -> Void)?
    private let externalTranscriptCleanup: TranscriptCleanupRequest

    init(
        externalTranscriptCleanup: @escaping TranscriptCleanupRequest = { text, appContext, settings in
            try await ExternalTranscriptCleanupClient.cleanup(text, appContext: appContext, settings: settings)
        },
        diarizerModelLoader: @escaping DiarizerModelLoader = { policy in
            try await DiarizerModels.download(configuration: policy.modelConfiguration)
        },
        vadLoader: @escaping VADLoader = { try await VadManager() },
        requiredBackendLoader: RequiredBackendLoader? = nil,
        diarizerLoadOperationTimeout: Duration = TranscriptionCoordinator.defaultDiarizerLoadOperationTimeout
    ) {
        self.externalTranscriptCleanup = externalTranscriptCleanup
        self.diarizerModelLoader = diarizerModelLoader
        self.vadLoader = vadLoader
        self.requiredBackendLoader = requiredBackendLoader
        self.diarizerLoadOperationTimeout = diarizerLoadOperationTimeout
    }

    @available(macOS 15, *)
    private var qwen3PostProcessor: Qwen3PostProcessor {
        if _qwen3PostProcessor == nil {
            _qwen3PostProcessor = Qwen3PostProcessor(
                modelURL: postProcessorModelURL,
                systemPrompt: postProcessorSystemPrompt
            )
        }
        return _qwen3PostProcessor as! Qwen3PostProcessor
    }

    @available(macOS 15, *)
    func setActivePostProcessor(option: PostProcessorOption, systemPrompt: String) async {
        postProcessorModelURL = option.modelURL
        postProcessorSystemPrompt = systemPrompt
        postProcessorModelId = option.id
        if let existing = _qwen3PostProcessor as? Qwen3PostProcessor {
            await existing.reconfigure(modelURL: option.modelURL, systemPrompt: systemPrompt)
        }
    }

    func setTranscriptCleanupSettings(_ settings: TranscriptCleanupSettings) async {
        transcriptCleanupSettings = settings
        postProcessorSystemPrompt = settings.systemPrompt
    }

    func setTranscriptCleanupWarningHandler(_ handler: (@MainActor (String?) -> Void)?) {
        transcriptCleanupWarningHandler = handler
    }

    private struct PostProcPairLogEntry: Encodable {
        let ts: String
        let raw: DictationLogMetadata
        let processed: DictationLogMetadata
        let model: String
        let asr: String
    }

    private func logPostProcPair(raw: String, processed: String, asr: String, model: String? = nil) {
        guard Qwen3PostProcessorLogging.isPairLoggingEnabled else { return }
        let logURL = AppIdentity.supportDirectoryURL.appendingPathComponent("postproc-pairs.jsonl")
        GuesliPaths.preconditionSafeForTestWrite(logURL)
        let iso8601 = ISO8601DateFormatter()
        iso8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ts = iso8601.string(from: Date())
        let entry = PostProcPairLogEntry(
            ts: ts,
            raw: DictationLogMetadata(text: raw),
            processed: DictationLogMetadata(text: processed),
            model: model ?? postProcessorModelId,
            asr: asr
        )
        guard var data = try? JSONEncoder().encode(entry) else { return }
        data.append(0x0A)
        try? FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: logURL.path) {
            if let fh = try? FileHandle(forWritingTo: logURL) {
                defer { try? fh.close() }
                fh.seekToEndOfFile()
                fh.write(data)
            }
        } else {
            try? data.write(to: logURL, options: .atomic)
        }
    }

    func preload(
        backend: BackendOption,
        enablePostProcessor: Bool = false,
        includeMeetingHelpers: Bool = true,
        meetingHelperTrigger: DiarizerPreloadTrigger = .unspecified,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil
    ) async {
        do {
            try await preloadRequired(
                backend: backend,
                enablePostProcessor: enablePostProcessor,
                includeMeetingHelpers: includeMeetingHelpers,
                meetingHelperTrigger: meetingHelperTrigger,
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        } catch {
            fputs("[guesli-native] preload failed for \(backend.backend)/\(backend.model): \(error)\n", stderr)
        }
    }

    func preloadRequired(
        backend: BackendOption,
        enablePostProcessor: Bool = false,
        includeMeetingHelpers: Bool = true,
        meetingHelperTrigger: DiarizerPreloadTrigger = .unspecified,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil
    ) async throws {
        activeBackend = backend.backend
        let startedAt = ContinuousClock.now

        if let requiredBackendLoader {
            try await requiredBackendLoader(backend)
        } else {
            switch backend.backend {
        case "fluidaudio":
            try await fluidTranscriber.loadModels(progress: progress, progressSnapshot: progressSnapshot)
        case "nemotron35":
            if #available(macOS 15, *) {
                let transcriber = try await getLoadedNemotron35Transcriber(progress: progress)
                // Warmup ANE so first dictation starts instantly
                fputs("[guesli-native] Nemotron 3.5 warmup: running silent chunk for ANE compilation...\n", stderr)
                var state = try await transcriber.makeStreamState()
                let silence = [Float](repeating: 0, count: transcriber.chunkSamples)
                _ = try await transcriber.transcribeChunk(samples: silence, state: &state)
                fputs("[guesli-native] Nemotron 3.5 warmup complete\n", stderr)
            } else {
                throw NSError(domain: "GuesliTranscriptionRuntime", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Nemotron 3.5 requires macOS 15 or later.",
                ])
            }
        case "gigaam_v3":
            try await onnxGigaAMTranscriber.loadModels(progress: progress)
        case "gigaam_v4":
            try await onnxGigaAMV4Transcriber.loadModels(progress: progress)
        case "gigaam_multilingual_v2":
            try await onnxGigaAMMultilingualV2Transcriber.loadModels(progress: progress)
        default:
            throw NSError(domain: "GuesliTranscriptionRuntime", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Unknown transcription backend: \(backend.backend)",
            ])
            }
        }

        await preloadPostProcessorIfNeeded(enabled: enablePostProcessor)
        let elapsed = startedAt.duration(to: .now).components
        let elapsedMs = Double(elapsed.seconds) * 1_000
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000
        DiagnosticsLog.write(
            "[asr-latency] stage=required_preload backend=\(backend.backend) model=\(backend.model) elapsed_ms=\(String(format: "%.1f", elapsedMs))"
        )

        if includeMeetingHelpers {
            startMeetingHelperPreloads(trigger: meetingHelperTrigger)
        }
    }

    private func startMeetingHelperPreloads(trigger: DiarizerPreloadTrigger) {
        startVADLoadIfNeeded()
        startDiarizerLoadIfNeeded(trigger: trigger)
    }

    private func startVADLoadIfNeeded() {
        guard vadManager == nil, vadLoadTask == nil else { return }
        let loader = vadLoader
        let startedAt = ContinuousClock.now
        vadLoadTask = Task { [weak self] in
            let result: Result<VadManager, Error>
            do {
                result = .success(try await loader())
            } catch {
                result = .failure(error)
            }
            await self?.finishVADLoad(result, startedAt: startedAt)
        }
    }

    private func finishVADLoad(
        _ result: Result<VadManager, Error>,
        startedAt: ContinuousClock.Instant
    ) {
        vadLoadTask = nil
        let elapsed = startedAt.duration(to: .now).components
        let elapsedMs = Double(elapsed.seconds) * 1_000
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000
        switch result {
        case .success(let manager):
            vadManager = manager
            DiagnosticsLog.write("[asr-latency] stage=vad_preload outcome=ok elapsed_ms=\(String(format: "%.1f", elapsedMs))")
            fputs("[guesli-native] Silero VAD loaded\n", stderr)
        case .failure(let error):
            DiagnosticsLog.write("[asr-latency] stage=vad_preload outcome=failed elapsed_ms=\(String(format: "%.1f", elapsedMs))")
            fputs("[guesli-native] VAD load failed (non-critical): \(error)\n", stderr)
        }
    }

    func preloadDiarizer(
        trigger: DiarizerPreloadTrigger = .unspecified,
        waitTimeout: Duration = TranscriptionCoordinator.defaultDiarizerLoadWaitTimeout
    ) async {
        if diarizerManager != nil { return }
        startDiarizerLoadIfNeeded(trigger: trigger)
        _ = await waitForActiveDiarizerLoad(timeout: waitTimeout)
    }

    private func startDiarizerLoadIfNeeded(trigger: DiarizerPreloadTrigger) {
        guard diarizerManager == nil, activeDiarizerLoadID == nil else { return }
        let policy = DiarizerRuntimePolicy.resolve(for: .current())
        let loadID = UUID()
        let loader = diarizerModelLoader
        let startedAt = ContinuousClock.now
        activeDiarizerLoadID = loadID
        didDiarizerLoadTimeOut = false
        DiagnosticsLog.write(
            "[asr-latency] stage=diarizer_preload outcome=started trigger=\(trigger.rawValue) compute=\(policy.computePolicy.rawValue)"
        )

        diarizerLoadTask = Task { [weak self] in
            let result: Result<DiarizerModels, Error>
            do {
                result = .success(try await loader(policy))
            } catch {
                result = .failure(error)
            }
            await self?.finishDiarizerLoad(
                id: loadID,
                result: result,
                policy: policy,
                startedAt: startedAt
            )
        }

        let operationTimeout = diarizerLoadOperationTimeout
        diarizerLoadTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: operationTimeout)
            } catch {
                return
            }
            await self?.timeoutDiarizerLoad(id: loadID)
        }
    }

    private func finishDiarizerLoad(
        id: UUID,
        result: Result<DiarizerModels, Error>,
        policy: DiarizerRuntimePolicy,
        startedAt: ContinuousClock.Instant
    ) {
        guard activeDiarizerLoadID == id else { return }
        let timedOut = didDiarizerLoadTimeOut
        diarizerLoadTimeoutTask?.cancel()
        diarizerLoadTimeoutTask = nil
        diarizerLoadTask = nil
        activeDiarizerLoadID = nil
        didDiarizerLoadTimeOut = false

        let elapsed = startedAt.duration(to: .now).components
        let elapsedMs = Double(elapsed.seconds) * 1_000
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000
        let outcome: DiarizerLoadWaitOutcome
        if timedOut {
            outcome = .timedOut
            fputs("[guesli-native] Diarization load timed out (non-critical)\n", stderr)
        } else {
            switch result {
            case .success(let models):
                let diarizer = DiarizerManager()
                diarizer.initialize(models: models)
                diarizerManager = diarizer
                outcome = .succeeded
                fputs("[guesli-native] Speaker diarization loaded (compute: \(policy.computePolicy.rawValue))\n", stderr)
            case .failure(let error):
                outcome = error is CancellationError ? .cancelled : .failed
                fputs("[guesli-native] Diarization load failed (non-critical): \(error)\n", stderr)
            }
        }
        DiagnosticsLog.write(
            "[asr-latency] stage=diarizer_preload outcome=\(String(describing: outcome)) compute=\(policy.computePolicy.rawValue) elapsed_ms=\(String(format: "%.1f", elapsedMs))"
        )
        resumeAllDiarizerLoadWaiters(with: outcome)
    }

    private func timeoutDiarizerLoad(id: UUID) {
        guard activeDiarizerLoadID == id else { return }
        let timedOutTask = diarizerLoadTask
        activeDiarizerLoadID = nil
        diarizerLoadTask = nil
        diarizerLoadTimeoutTask = nil
        didDiarizerLoadTimeOut = false
        timedOutTask?.cancel()
        resumeAllDiarizerLoadWaiters(with: .timedOut)
    }

    private func waitForActiveDiarizerLoad(timeout: Duration) async -> DiarizerLoadWaitOutcome {
        if diarizerManager != nil { return .succeeded }
        guard activeDiarizerLoadID != nil else { return .failed }
        if didDiarizerLoadTimeOut { return .timedOut }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                let timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    await self?.resumeDiarizerLoadWaiter(id: waiterID, with: .timedOut)
                }
                diarizerLoadWaiters[waiterID] = DiarizerLoadWaiter(
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
            }
        } onCancel: { [weak self] in
            Task { await self?.resumeDiarizerLoadWaiter(id: waiterID, with: .cancelled) }
        }
    }

    private func resumeDiarizerLoadWaiter(id: UUID, with outcome: DiarizerLoadWaitOutcome) {
        guard let waiter = diarizerLoadWaiters.removeValue(forKey: id) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: outcome)
    }

    private func resumeAllDiarizerLoadWaiters(with outcome: DiarizerLoadWaitOutcome) {
        let waiters = diarizerLoadWaiters.values
        diarizerLoadWaiters.removeAll()
        for waiter in waiters {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: outcome)
        }
    }

    #if DEBUG
    func helperPreloadStateForTesting() -> (vadLoading: Bool, diarizerLoading: Bool, waiterCount: Int) {
        (vadLoadTask != nil, activeDiarizerLoadID != nil, diarizerLoadWaiters.count)
    }
    #endif

    func preloadPostProcessorIfNeeded(enabled: Bool) async {
        guard enabled, transcriptCleanupSettings.provider == .local else { return }
        if #available(macOS 15, *) {
            do {
                try await qwen3PostProcessor.prepare()
            } catch {
                Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor preload failed: \(error)")
            }
        }
    }

    func transcribeVoiceCommand(at url: URL, backend: BackendOption) async throws -> SpeechTranscriptionResult {
        removeArtifacts(try await route(url: url, backend: backend))
    }

    func generateVoiceCommand(_ prompt: String) async throws -> String {
        guard #available(macOS 15, *) else { throw VoiceCommandError.requiresNewerMacOS }
        return try await qwen3PostProcessor.generateVoiceCommand(prompt)
    }

    func transcribeDictation(
        at url: URL,
        backend: BackendOption,
        enablePostProcessor: Bool = false,
        customWords: [[String: Any]] = [],
        appContext: String? = nil,
        onRecognizedText: (@Sendable (String) async -> Void)? = nil
    ) async throws -> SpeechTranscriptionResult {
        // Qwen3 post-processing is intentionally dictation-only. Meeting transcription should keep raw backend/Parakeet output.
        var result = try await route(url: url, backend: backend)
        result = removeArtifacts(result)
        await onRecognizedText?(result.text)
        try Task.checkCancellation()
        if !result.text.isEmpty {
            Qwen3PostProcessorLogging.logVerbose("Dictation raw transcript after artifact cleanup: \(DictationLogMetadata(text: result.text).summary)")
        }
        result = await postProcessDictationIfNeeded(
            result,
            backend: backend,
            enabled: enablePostProcessor,
            appContext: appContext
        ) ?? removeFillersWithLogging(result)
        let corrected = applyCustomWords(result, customWords: customWords)
        let normalizedText = Qwen3PostProcessorOutputCleaner.normalizePunctuationSpacing(corrected.text)
        let final = SpeechTranscriptionResult(
            text: Qwen3PostProcessorOutputCleaner.appendSentenceFinalPeriodIfNeeded(normalizedText),
            segments: corrected.segments
        )
        if !final.text.isEmpty {
            Qwen3PostProcessorLogging.logVerbose("Dictation final transcript: \(DictationLogMetadata(text: final.text).summary)")
        }
        return final
    }

    func transcribeMeeting(
        at url: URL,
        samples: [Float]? = nil,
        backend: BackendOption
    ) async throws -> SpeechTranscriptionResult {
        // Meetings intentionally skip Qwen/custom-word post-processing. Keep deterministic artifact/filler cleanup only.
        cleanMeetingTranscript(try await route(url: url, samples: samples, backend: backend))
    }

    func transcribeMeetingBatchWithONNXGigaAM(
        samplesBatch: [[Float]],
        backend: BackendOption
    ) async throws -> [SpeechTranscriptionResult] {
        let results = try await transcribeWithONNXGigaAMBatch(samplesBatch: samplesBatch, backend: backend)
        return results.map { cleanMeetingTranscript($0) }
    }

    func transcribeMeetingChunk(
        at url: URL,
        backend: BackendOption
    ) async throws -> SpeechTranscriptionResult {
        // Meeting chunks intentionally skip Qwen/custom-word post-processing for reconciliation.
        // Run VAD to skip silent chunks (prevents hallucinations)
        if let vadManager {
            do {
                let vadResults = try await vadManager.process(url)
                let hasSpeech = vadResults.contains { $0.probability > 0.5 }
                if !hasSpeech {
                    fputs("[guesli-native] VAD: chunk is silent, skipping transcription\n", stderr)
                    return SpeechTranscriptionResult(text: "", segments: [])
                }
            } catch {
                fputs("[guesli-native] VAD check failed, transcribing anyway: \(error)\n", stderr)
            }
        }
        return cleanMeetingTranscript(try await route(url: url, backend: backend))
    }

    func diarizeSystemAudio(at url: URL) async throws -> DiarizationResult? {
        let samples = try AudioConverter().resampleAudioFile(url)
        return try diarizeSystemAudio(samples: samples)
    }

    func diarizeSystemAudio(samples: [Float]) throws -> DiarizationResult? {
        guard let diarizerManager, diarizerManager.isAvailable else {
            fputs("[guesli-native] diarization not available, skipping\n", stderr)
            return nil
        }
        fputs("[guesli-native] running speaker diarization on system audio...\n", stderr)
        let result = try diarizerManager.performCompleteDiarization(samples, sampleRate: 16000)
        let speakerCount = Set(result.segments.map(\.speakerId)).count
        fputs("[guesli-native] diarization complete: \(result.segments.count) segments, \(speakerCount) speakers\n", stderr)
        return result
    }

    func getVadManager() -> VadManager? {
        vadManager
    }

    func getDiarizerManager(
        waitTimeout: Duration = TranscriptionCoordinator.defaultDiarizerLoadWaitTimeout
    ) async -> DiarizerManager? {
        if diarizerManager == nil {
            await preloadDiarizer(waitTimeout: waitTimeout)
        }
        return diarizerManager
    }

    func shutdown() async {
        vadLoadTask?.cancel()
        vadLoadTask = nil
        diarizerLoadTask?.cancel()
        diarizerLoadTimeoutTask?.cancel()
        diarizerLoadTask = nil
        diarizerLoadTimeoutTask = nil
        activeDiarizerLoadID = nil
        didDiarizerLoadTimeOut = false
        resumeAllDiarizerLoadWaiters(with: .cancelled)
        await fluidTranscriber.shutdown()
        await onnxGigaAMTranscriber.shutdown()
        await onnxGigaAMV4Transcriber.shutdown()
        await onnxGigaAMMultilingualV2Transcriber.shutdown()
        if #available(macOS 15, *) {
            if let nemotron35 = _nemotron35Transcriber as? Nemotron35StreamingTranscriber {
                await nemotron35.shutdown()
            }
            if let postProcessor = _qwen3PostProcessor as? Qwen3PostProcessor {
                await postProcessor.shutdown()
            }
        }
    }

    private func removeFillers(_ result: SpeechTranscriptionResult) -> SpeechTranscriptionResult {
        let filtered = FillerWordFilter.apply(result.text)
        return SpeechTranscriptionResult(text: filtered, segments: result.segments)
    }

    private func removeFillersWithLogging(_ result: SpeechTranscriptionResult) -> SpeechTranscriptionResult {
        let start = CFAbsoluteTimeGetCurrent()
        let filtered = removeFillers(result)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        if filtered.text != result.text {
            Qwen3PostProcessorLogging.logVerbose("FillerWordFilter applied in \(String(format: "%.1f", elapsedMs))ms -> \(DictationLogMetadata(text: filtered.text).summary)")
        } else {
            Qwen3PostProcessorLogging.logVerbose("FillerWordFilter skipped effective changes (\(String(format: "%.1f", elapsedMs))ms)")
        }
        return filtered
    }

    private func cleanMeetingTranscript(_ result: SpeechTranscriptionResult) -> SpeechTranscriptionResult {
        normalizePunctuationSpacing(removeFillers(removeArtifacts(result)))
    }

    private func removeArtifacts(_ result: SpeechTranscriptionResult) -> SpeechTranscriptionResult {
        let filtered = TranscriptionEngineArtifactsFilter.apply(result.text)
        return SpeechTranscriptionResult(text: filtered, segments: filtered.isEmpty ? [] : result.segments)
    }

    private func normalizePunctuationSpacing(_ result: SpeechTranscriptionResult) -> SpeechTranscriptionResult {
        let normalized = Qwen3PostProcessorOutputCleaner.normalizePunctuationSpacing(result.text)
        return SpeechTranscriptionResult(text: normalized, segments: normalized.isEmpty ? [] : result.segments)
    }

    func postProcessDictationIfNeeded(
        _ result: SpeechTranscriptionResult,
        backend: BackendOption,
        enabled: Bool,
        appContext: String? = nil
    ) async -> SpeechTranscriptionResult? {
        guard enabled else {
            Qwen3PostProcessorLogging.logVerbose("Transcript cleanup disabled for dictation")
            return nil
        }
        guard !result.text.isEmpty else {
            Qwen3PostProcessorLogging.logVerbose("Transcript cleanup skipped: empty transcript")
            return nil
        }

        if transcriptCleanupSettings.provider != .local {
            do {
                Qwen3PostProcessorLogging.logVerbose("External transcript cleanup forced by toggle")
                let start = CFAbsoluteTimeGetCurrent()
                let trimmed = try await externalTranscriptCleanup(
                    result.text,
                    appContext,
                    transcriptCleanupSettings
                )
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
                Qwen3PostProcessorLogging.logVerbose("External transcript cleanup applied via \(transcriptCleanupSettings.provider.label) to \(backend.label) in \(String(format: "%.1f", elapsedMs))ms (chars=\(trimmed.count))")
                Qwen3PostProcessorLogging.logVerbose("External transcript cleanup final output: \(DictationLogMetadata(text: trimmed).summary)")
                await transcriptCleanupWarningHandler?(nil)
                logPostProcPair(
                    raw: result.text,
                    processed: trimmed,
                    asr: backend.backend,
                    model: transcriptCleanupSettings.provider.rawValue
                )
                return SpeechTranscriptionResult(
                    text: trimmed,
                    // Original ASR segments describe pre-cleanup text. Keep them only for debug diagnostics.
                    segments: Qwen3PostProcessorLogging.isVerboseEnabled && !trimmed.isEmpty ? result.segments : []
                )
            } catch {
                let warning = TranscriptCleanupFailureSurface.warning(
                    provider: transcriptCleanupSettings.provider,
                    error: error
                )
                DiagnosticsLog.write("[transcript-cleanup] \(warning)")
                await transcriptCleanupWarningHandler?(warning)
                Qwen3PostProcessorLogging.logVerbose("External transcript cleanup failed, falling back: \(error)")
                return nil
            }
        }

        guard #available(macOS 15, *) else {
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor skipped: requires macOS 15+")
            return nil
        }

        do {
            // The explicit toggle means "always try cleanup" for dictation.
            // Trigger heuristics were removed; the only remaining heuristic here preserves deletion-cue empty output.
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor forced by toggle")
            let start = CFAbsoluteTimeGetCurrent()
            let processed = try await qwen3PostProcessor.process(result.text, appContext: appContext)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            let trimmed = processed.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty, !Qwen3DeletionCueDetector.containsDeletionCue(result.text) {
                Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor returned empty output in \(String(format: "%.1f", elapsedMs))ms; falling back")
                return nil
            }
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor applied to \(backend.label) in \(String(format: "%.1f", elapsedMs))ms (chars=\(trimmed.count))")
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor final output: \(DictationLogMetadata(text: trimmed).summary)")
            logPostProcPair(raw: result.text, processed: trimmed, asr: backend.backend)
            return SpeechTranscriptionResult(
                text: trimmed,
                // Original ASR segments describe pre-cleanup text. Keep them only for debug diagnostics.
                segments: Qwen3PostProcessorLogging.isVerboseEnabled && !trimmed.isEmpty ? result.segments : []
            )
        } catch {
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor failed, falling back: \(error)")
            return nil
        }
    }

    private func applyCustomWords(_ result: SpeechTranscriptionResult, customWords: [[String: Any]]) -> SpeechTranscriptionResult {
        guard !customWords.isEmpty, !result.text.isEmpty else { return result }
        let entries = customWords.compactMap { dict -> CustomWord? in
            guard let word = dict["word"] as? String else { return nil }
            let threshold = dict["matchingThreshold"] as? Double ?? 0.85
            return CustomWord(word: word, replacement: dict["replacement"] as? String, matchingThreshold: threshold)
        }
        guard !entries.isEmpty else { return result }
        let correctedText = CustomWordMatcher.apply(text: result.text, customWords: entries)
        return SpeechTranscriptionResult(text: correctedText, segments: result.segments)
    }

    private func route(
        url: URL,
        samples: [Float]? = nil,
        backend: BackendOption
    ) async throws -> SpeechTranscriptionResult {
        switch backend.backend {
        case "nemotron35":
            return try await transcribeWithNemotron35(url: url, samples: samples)
        case "gigaam_v3", "gigaam_v4", "gigaam_multilingual_v2":
            return try await transcribeWithONNXGigaAM(url: url, samples: samples, backend: backend)
        case "fluidaudio":
            return try await transcribeWithFluidAudio(url: url, language: parakeetLanguage)
        default:
            throw NSError(domain: "GuesliTranscriptionRuntime", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Unknown transcription backend: \(backend.backend)",
            ])
        }
    }

    // MARK: - FluidAudio (Parakeet on ANE)

    private func transcribeWithFluidAudio(
        url: URL,
        language: ParakeetLanguage
    ) async throws -> SpeechTranscriptionResult {
        fputs("[guesli-native] transcribing with FluidAudio: \(url.lastPathComponent)\n", stderr)
        let result = try await fluidTranscriber.transcribe(wavURL: url, language: language.isoCode)
        fputs("[guesli-native] FluidAudio result: \(DictationLogMetadata(text: result.text).summary) (took \(String(format: "%.3f", result.processingTime))s)\n", stderr)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = (result.tokenTimings ?? []).map { timing in
            SpeechSegment(start: timing.startTime, end: timing.endTime, text: timing.token)
        }
        return SpeechTranscriptionResult(
            text: text,
            segments: segments.isEmpty && !text.isEmpty ? [SpeechSegment(start: 0, end: result.duration, text: text)] : segments
        )
    }

    // MARK: - GigaAM v3 E2E CTC / v4 and Multilingual v2 RNNT INT8 (ONNX Runtime helper)

    private func onnxGigaAMTranscriber(for backend: BackendOption) -> ONNXGigaAMTranscriber {
        switch backend.backend {
        case ONNXGigaAMRNNTModelStore.v4.backendIdentifier: return onnxGigaAMV4Transcriber
        case ONNXGigaAMRNNTModelStore.multilingualV2.backendIdentifier: return onnxGigaAMMultilingualV2Transcriber
        default: return onnxGigaAMTranscriber
        }
    }

    private func transcribeWithONNXGigaAM(
        url: URL,
        samples: [Float]? = nil,
        backend: BackendOption
    ) async throws -> SpeechTranscriptionResult {
        fputs("[guesli-native] transcribing with ONNX \(backend.label): \(url.lastPathComponent)\n", stderr)
        let transcriber = onnxGigaAMTranscriber(for: backend)
        let result: ONNXGigaAMTranscriptionResult
        if let samples {
            result = try await transcriber.transcribe(samples: samples, sampleRate: 16_000)
        } else {
            result = try await transcriber.transcribe(wavURL: url)
        }
        fputs("[guesli-native] ONNX GigaAM result: \(DictationLogMetadata(text: result.text).summary) (took \(String(format: "%.3f", result.processingTime))s)\n", stderr)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SpeechTranscriptionResult(
            text: text,
            segments: text.isEmpty ? [] : [SpeechSegment(start: 0, end: result.duration, text: text)]
        )
    }

    private func transcribeWithONNXGigaAMBatch(
        samplesBatch: [[Float]],
        backend: BackendOption
    ) async throws -> [SpeechTranscriptionResult] {
        fputs("[guesli-native] transcribing \(samplesBatch.count) segments with ONNX \(backend.label) batch\n", stderr)
        let results = try await onnxGigaAMTranscriber(for: backend).transcribe(
            samplesBatch: samplesBatch,
            sampleRate: 16_000
        )
        fputs("[guesli-native] ONNX GigaAM batch completed (items=\(results.count))\n", stderr)
        return results.map { result in
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return SpeechTranscriptionResult(
                text: text,
                segments: text.isEmpty ? [] : [SpeechSegment(start: 0, end: result.duration, text: text)]
            )
        }
    }

    // MARK: - Nemotron 3.5 Streaming (RNNT CoreML on ANE)

    private func transcribeWithNemotron35(url: URL, samples: [Float]? = nil) async throws -> SpeechTranscriptionResult {
        if #available(macOS 15, *) {
            fputs("[guesli-native] transcribing with Nemotron 3.5: \(url.lastPathComponent)\n", stderr)
            let transcriber = try await getLoadedNemotron35Transcriber()
            let result: (text: String, processingTime: Double)
            if let samples {
                result = try await transcriber.transcribe(samples: samples)
            } else {
                result = try await transcriber.transcribe(wavURL: url)
            }
            fputs("[guesli-native] Nemotron 3.5 result: \(DictationLogMetadata(text: result.text).summary) (took \(String(format: "%.3f", result.processingTime))s)\n", stderr)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return SpeechTranscriptionResult(
                text: text,
                segments: text.isEmpty ? [] : [SpeechSegment(start: 0, end: 0, text: text)]
            )
        } else {
            throw NSError(domain: "Guesli", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Nemotron 3.5 requires macOS 15 or later.",
            ])
        }
    }

}
