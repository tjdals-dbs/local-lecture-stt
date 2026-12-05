import Foundation

/// User-requested versions. Successful full runs atomically replace canonical
/// text through the transcript repository; partial runs wait for explicit apply.
actor FileRetranscriptionService: Retranscribing {
    private let roots: StorageRootManager
    private let activity: SessionActivityRegistry
    private let transcripts: FileTranscriptRepository
    private let readAudio: FileSpeechRecoveryStore.AudioReader
    private let beforeCheckpoint: @Sendable (RetranscriptionRun) throws -> Void
    private let actions: any SessionFileActions
    private var running = false
    init(roots: StorageRootManager, activity: SessionActivityRegistry, transcripts: FileTranscriptRepository,
         actions: any SessionFileActions = MacSessionFileActions(),
         readAudio: @escaping FileSpeechRecoveryStore.AudioReader = FileSpeechRecoveryStore.decode,
         beforeCheckpoint: @escaping @Sendable (RetranscriptionRun) throws -> Void = { _ in }) {
        self.roots = roots; self.activity = activity; self.actions = actions; self.readAudio = readAudio
        self.transcripts = transcripts
        self.beforeCheckpoint = beforeCheckpoint
    }
    func history(at location: SessionLocation) async throws -> RetranscriptionHistory {
        let lease = try await roots.acquireReadLease(to: location.rootID)
        do {
            let files = try FinalizationFileAccess(root: lease.rootURL, location: location, allowMissingRecovery: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: files.directory.path)
            var runs: [RetranscriptionRun] = []; var unreadable: [String] = []
            var backups: [TranscriptBackup] = []
            for name in names where name.hasPrefix("retranscript-") && name.hasSuffix(".json") {
                do {
                    let run = try files.readJSON(RetranscriptionRun.self, name)
                    try run.validate(at: location, name: name); runs.append(run)
                } catch { unreadable.append(name) }
            }
            for name in names where name.hasPrefix("transcript-before-") && name.hasSuffix(".json") {
                do {
                    guard let id = UUID(uuidString: String(name.dropFirst(18).dropLast(5))),
                          name == "transcript-before-\(id.uuidString.lowercased()).json" else { throw SessionDetailFailure.conflict }
                    let document = try files.readJSON(TranscriptDocument.self, name)
                    let metadata = try files.readJSON(SessionMetadataDocument.self, "metadata.json")
                    try TranscriptCanonical.validate(document, sessionID: location.sessionID, duration: metadata.activeDurationMs)
                    backups.append(.init(id: id, document: document))
                } catch { unreadable.append(name) }
            }
            try files.validateDirectories(); await lease.release()
            let sorted = runs.sorted { $0.createdAt > $1.createdAt }
            return .init(runs: sorted, unreadable: unreadable.sorted(),
                         backups: backups.sorted { $0.id.uuidString < $1.id.uuidString })
        } catch { await lease.release(); throw error }
    }
    func reveal(_ run: RetranscriptionRun, at location: SessionLocation) async throws {
        let lease = try await roots.acquireReadLease(to: location.rootID)
        do {
            let files = try FinalizationFileAccess(root: lease.rootURL, location: location, allowMissingRecovery: true)
            let name = run.stem + ".json"
            try run.validate(at: location, name: name)
            guard let stamp = try files.identity(name) else { throw SessionDetailFailure.unavailable }
            try await actions.reveal(files.url(name)); try files.verify(stamp)
            await lease.release()
        } catch { await lease.release(); throw error }
    }
    func run(at location: SessionLocation, model: RecordingSpeechModel, language: LanguageMode,
             selection: RetranscriptionSelection? = nil,
             progress: @escaping @Sendable (RetranscriptionRun) async -> Void) async throws -> RetranscriptionRun {
        try await run(at: location, model: model, language: language, selection: selection, audioSource: nil, progress: progress)
    }
    func run(at location: SessionLocation, model: RecordingSpeechModel, language: LanguageMode,
             selection: RetranscriptionSelection?, audioSource: RecordingAudioSource?,
             progress: @escaping @Sendable (RetranscriptionRun) async -> Void) async throws -> RetranscriptionRun {
        guard !running else { throw SessionDetailFailure.busy }
        running = true
        defer { running = false }
        guard let claim = await activity.claimRetranscription(at: location) else { throw SessionDetailFailure.busy }
        do {
            let lease = try await roots.acquireWriteLease(to: location.rootID)
            do {
                let files = try FinalizationFileAccess(root: lease.rootURL, location: location, allowMissingRecovery: true)
                let result = try await process(files: files, model: model, language: language, selection: selection, audioSource: audioSource, progress: progress)
                if result.state == .complete, selection == nil {
                    try Task.checkCancellation()
                    _ = try await transcripts.applyRetranscription(result.id, at: location)
                }
                await lease.release(); await activity.release(claim)
                return result
            } catch { await lease.release(); throw error }
        } catch { await activity.release(claim); throw error }
    }
    func apply(_ run: RetranscriptionRun, at location: SessionLocation) async throws {
        guard let claim = await activity.claimUserOperation(at: location) else { throw SessionDetailFailure.busy }
        do {
            _ = try await transcripts.applyRetranscription(run.id, at: location)
            await activity.release(claim)
        } catch { await activity.release(claim); throw error }
    }
    private func process(files: FinalizationFileAccess, model: RecordingSpeechModel, language: LanguageMode,
                         selection: RetranscriptionSelection?, audioSource: RecordingAudioSource?,
                         progress: @escaping @Sendable (RetranscriptionRun) async -> Void) async throws -> RetranscriptionRun {
        try Task.checkCancellation()
        let metadataBefore = try files.identity("metadata.json")
        let metadata = try files.readJSON(SessionMetadataDocument.self, "metadata.json")
        let checkpoint = try files.readJSON(FinalizationCheckpointDocument.self, FinalizationFileAccess.checkpoint)
        guard metadata.sessionId == files.location.sessionID, checkpoint.sessionId == metadata.sessionId,
              checkpoint.completedSteps.contains(.metadataCompleted),
              [.completed, .interrupted].contains(metadata.status), [.completed, .interrupted].contains(metadata.captureOutcome),
              metadata.activeDurationMs.rawValue > 0,
              let metadataStamp = metadataBefore, try files.identity("metadata.json") == metadataStamp else {
            throw SessionDetailFailure.notFinalized
        }
        if try files.identity(SpeechRecoveryDocument.path) != nil {
            let recovery = try files.readJSON(SpeechRecoveryDocument.self, SpeechRecoveryDocument.path)
            try recovery.validate(metadata: metadata)
            guard !recovery.summary.requiresWork else { throw SessionDetailFailure.notFinalized }
        } else if metadata.transcript.recovery != nil { throw TranscriptFailure(code: .missingCanonical) }
        let tracksStamp = try files.identity(SessionAudioTracks.path)
        let audio = try files.fingerprint(FileAudioTracks.path(audioSource, files: files))
        let base = try files.fingerprint("transcript.json")
        let original = try files.readJSON(TranscriptDocument.self, "transcript.json")
        try files.verify(base)
        try TranscriptCanonical.validate(original, sessionID: metadata.sessionId, duration: metadata.activeDurationMs)
        if let selection {
            guard try RetranscriptionSelection.resolve(selection.requested, in: original, duration: metadata.activeDurationMs.rawValue,
                explicitlySelectedSegmentIDs: selection.explicitlySelectedSegmentIDs) == selection else {
                throw TranscriptFailure(code: .editConflict)
            }
        }
        let session = STTSessionConfiguration(sessionID: metadata.sessionId, operationID: .init(UUID()),
                                               model: model.configuration, languageMode: language)
        var run = RetranscriptionRun(schemaVersion: 1, id: UUID(), sessionID: metadata.sessionId, createdAt: Date(),
            session: session, modelSettings: model.settings, sourceSHA256: audio.sha256,
            durationMs: metadata.activeDurationMs.rawValue, processedMs: 0, state: .processing, segments: [],
            selection: selection, baseTranscriptSHA256: base.sha256, audioSource: audioSource)
        let path = run.stem + ".json"
        guard try files.identity(path) == nil else { throw SessionDetailFailure.conflict }
        var owned: FinalizationFileEvidence?
        func save(_ value: RetranscriptionRun) throws {
            guard try files.identity(SessionAudioTracks.path) == tracksStamp else { throw AudioFinalizationCode.identityChanged }
            try files.verify(audio); try files.verify(metadataStamp); try files.verify(base)
            guard try files.identity(path) == owned else { throw AudioFinalizationCode.identityChanged }
            try value.validate(at: files.location, name: path)
            let data = try JSONEncoder().encode(value)
            guard data.count <= 16 * 1024 * 1024 else { throw AudioFinalizationCode.persistence }
            try beforeCheckpoint(value)
            try files.writeData(data, path); owned = try files.identity(path)
        }
        func exports(_ value: RetranscriptionRun) throws {
            try files.verify(audio); try files.verify(metadataStamp)
            let notice = "[\(value.selection == nil ? "전체" : "부분") 재전사: \(value.state.rawValue), 입력 \(value.audioSource?.label ?? "녹음 당시 전사 입력"), 처리 \(value.processedMs)/\(value.totalMs) ms]\n"
            let body = value.segments.map { "[\(TranscriptRenderer.timestamp($0.startMs))] \($0.text)" }.joined(separator: "\n")
            let text = notice + body + "\n"
            let provenance = String(decoding: try JSONEncoder().encode(value.session), as: UTF8.self)
            for (suffix, content) in [(".txt", text), (".md", "# \(value.selection == nil ? "전체" : "부분") 재전사\n\n설정: `" + provenance + "`\n\n" + text)] {
                guard try files.identity(value.stem + suffix) == nil else { throw SessionDetailFailure.conflict }
                try files.writeData(Data(content.utf8), value.stem + suffix)
            }
        }
        try save(run); await progress(run)
        let engine = model.engine
        let control = AudioFinalizationControl()
        var unloaded = false
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await engine.load(session.model); try await engine.start(session)
                var reconciler = TranscriptReconciler(session: session)
                let rangeStart = selection?.effective.start ?? 0
                let rangeEnd = selection?.effective.end ?? run.durationMs
                var start = rangeStart; var sequence: Int64 = 0
                var detected: LanguageCode? = language == .automatic ? nil : try LanguageCode(language == .korean ? "ko" : "en")
                while start < rangeEnd {
                    try Task.checkCancellation(); try files.verify(metadataStamp); try files.verify(audio)
                    let end = start + min(20_000, rangeEnd - start)
                    var samples = try await readAudio(files, audio, .init(start, end), control)
                    // An incomplete decode must not silently publish success for an uncovered range.
                    guard abs(Int64(samples.count) - (end - start) * 16) <= 16, !samples.isEmpty else {
                        throw AudioFinalizationCode.decode
                    }
                    // AVFoundation's resampler may omit a few filter-tail frames. Keep the
                    // declared millisecond clock exact so the next overlap has the same boundary.
                    let expectedFrames = Int((end - start) * 16)
                    if samples.count < expectedFrames { samples += Array(repeating: 0, count: expectedFrames - samples.count) }
                    else if samples.count > expectedFrames { samples = Array(samples.prefix(expectedFrames)) }
                    let window = try SpeechWindow(samples: samples, endingAt: start * 16 + Int64(samples.count),
                        overlapFrames: sequence == 0 ? 0 : 16_000, boundary: .maximumDuration)
                    let request = try STTInferenceRequest(session: session, requestID: .init(UUID()), sequence: sequence,
                        mediaStart: window.mediaStart, audio: window.audio,
                        decodingHints: session.model.options.quality.hints(context: run.segments.last?.text ?? ""))
                    let feed = try await engine.infer(request)
                    var final: STTResponse?; var revision: Int64 = 0
                    for await response in try feed.events() {
                        try Task.checkCancellation()
                        guard response.context == request.context, response.revision > revision else { throw STTEngineError(.invalidResponse) }
                        revision = response.revision
                        if let failure = response.failure { throw failure }
                        if response.kind == .final { final = response }
                    }
                    guard let final else { throw STTEngineError(.invalidResponse) }
                    if let value = final.detectedLanguage {
                        guard detected == nil || detected == value else { throw STTEngineError(.invalidResponse) }
                        detected = value
                    }
                    if let detected {
                        let additions = try reconciler.reconcile(final, for: window, language: detected)
                        run.segments += try additions.map { s in
                            try TranscriptSegment(id: TranscriptReconciler.id(session: .init(run.id), sequence: s.sequence.rawValue),
                                sequence: s.sequence, startMs: s.startMs, endMs: s.endMs,
                                originalText: s.originalText, text: s.text, language: s.language)
                        }
                    }
                    else if !final.segments.isEmpty { throw STTEngineError(.invalidResponse) }
                    run.processedMs = end - rangeStart
                    try Task.checkCancellation(); try save(run); await progress(run)
                    if end == rangeEnd { break }
                    start = end - 1_000; sequence += 1
                }
                try await engine.end(); await engine.unload(); unloaded = true
                try Task.checkCancellation(); try files.verify(audio, contents: true)
                run.state = .complete
                try exports(run)
                try save(run); await progress(run)
                return run
            } catch {
                let cancelled = Task.isCancelled || (error as? STTEngineError)?.code == .cancelled
                if !unloaded { try? await engine.cancel(); await engine.unload(); unloaded = true }
                run.state = cancelled ? .cancelled : .failed
                run.failure = cancelled ? "cancelled" : (error as? STTEngineError)?.code.rawValue ?? SessionDetailDiagnostics.code(error)
                // A failed checkpoint is surfaced, not hidden by the original inference error.
                try save(run); await progress(run)
                return run
            }
        } onCancel: {
            control.cancel()
            // Engine cancellation is idempotent; the operation always joins unload before releasing its leases.
            Task { try? await engine.cancel() }
        }
    }
}
