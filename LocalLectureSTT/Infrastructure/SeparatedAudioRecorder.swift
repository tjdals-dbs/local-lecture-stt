import Foundation

struct SeparatedAudioRecorderFactory: AudioRecorderMaking {
    let roots: StorageRootManager
    func makeRecorder() -> any AudioRecorder { AVFoundationAudioRecorder(roots: roots) }
    func makeRecorder(inputs: RecordingInputConfiguration) -> any AudioRecorder {
        if inputs == .microphone { return makeRecorder() }
        let secondary = inputs.secondarySource.map {
            AVFoundationAudioRecorder(outputLeases: StorageRecoveryAudioOutputLeaseProvider(roots: roots, secondarySource: $0),
                writerFactory: AVAssetWriterBackendFactory(), converterFactory: AVAudioPCMConverterFactory())
        }
        return SeparatedAudioRecorder(roots: roots, inputs: inputs, primary: makeRecorder(), secondary: secondary)
    }
}

/// One ordered recording drain writes both independent sinks. Existing sinks
/// retain ownership of conversion, backend cleanup and exact-once scope release.
actor SeparatedAudioRecorder: AudioRecorder {
    private let roots: StorageRootManager
    private let inputs: RecordingInputConfiguration
    private let primary: any AudioRecorder
    private let secondary: (any AudioRecorder)?
    private let gate = AudioRecorderOperationGate()
    private var lease: StorageRootWriteLease?
    private var files: FinalizationFileAccess?
    private var stamp: FinalizationFileEvidence?
    private var document: SessionAudioTracks?
    private var state: AudioRecorderState = .idle
    private var failure: AudioRecorderError?
    private var primaryStarted = false
    private var secondaryStarted = false
    private var observers: [Task<Void, Never>] = []
    private let stream: AsyncStream<AudioRecorderEvent>
    private let continuation: AsyncStream<AudioRecorderEvent>.Continuation
    private var lastCheckpoint: Int64 = 0
    private var cleanupFinished = false
    init(roots: StorageRootManager, inputs: RecordingInputConfiguration,
         primary: any AudioRecorder, secondary: (any AudioRecorder)?) {
        self.roots = roots; self.inputs = inputs; self.primary = primary; self.secondary = secondary
        let pair = AsyncStream<AudioRecorderEvent>.makeStream(bufferingPolicy: .unbounded)
        stream = pair.stream; continuation = pair.continuation
    }
    func currentState() -> AudioRecorderState { state }
    func events() -> AsyncStream<AudioRecorderEvent> { stream }
    func start(at location: SessionLocation, expectedCaptureGeneration: UInt64) async throws {
        await gate.acquire()
        guard state == .idle else { await gate.release(); throw AudioRecorderError(.alreadyStarted) }
        do {
            state = .starting
            try inputs.validate()
            let lease = try await roots.acquireWriteLease(to: location.rootID); self.lease = lease
            let files = try FinalizationFileAccess(root: lease.rootURL, location: location); self.files = files
            guard try files.identity(SessionAudioTracks.path) == nil else { throw AudioRecorderError(.recoveryArtifactExists) }
            let paths = ["audio.m4a", FinalizationFileAccess.source] + (inputs.secondarySource.map { [$0.secondaryPath, "recovery/" + $0.recoveryName] } ?? [])
            for path in paths where try files.identity(path) != nil { throw AudioRecorderError(.recoveryArtifactExists) }
            document = .init(sessionID: location.sessionID, configuration: inputs)
            try save()
            try await primary.start(at: location, expectedCaptureGeneration: expectedCaptureGeneration); primaryStarted = true
            if let secondary {
                try await secondary.start(at: location, expectedCaptureGeneration: expectedCaptureGeneration); secondaryStarted = true
            }
            for writer in [primary] + (secondary.map { [$0] } ?? []) {
                observers.append(Task { [weak self] in
                    for await event in await writer.events() {
                        guard !Task.isCancelled else { return }
                        if case let .terminalFailure(_, code, _) = event { await self?.observeFailure(code) }
                    }
                })
            }
            state = .recording
            await gate.release()
        } catch {
            let typed = markFailure(error)
            _ = await finishSinks(); await release()
            await gate.release(); throw typed
        }
    }
    func append(_ chunk: PCMChunk) async throws {
        await gate.acquire()
        do {
            if let failure { throw failure }
            guard state == .recording, var doc = document else { throw AudioRecorderError(.invalidLifecycle) }
            guard chunk.missingSources.allSatisfy(inputs.mode.sources.contains),
                  (secondary == nil) == (chunk.companionSamples == nil) else { throw AudioRecorderError(.inputFormatUnsupported) }
            try await primary.append(chunk)
            if let secondary {
                guard let samples = chunk.companionSamples else { throw AudioRecorderError(.inputFormatUnsupported) }
                try await secondary.append(.init(generation: chunk.generation, sequence: chunk.sequence, format: chunk.format,
                    frameCount: chunk.frameCount, sourceSampleTime: chunk.sourceSampleTime, samples: samples, segmentEpoch: chunk.segmentEpoch))
            }
            let first = doc.securedFrames, end = first + Int64(chunk.frameCount)
            for source in chunk.missingSources {
                if let index = doc.gaps.lastIndex(where: { $0.source == source }), doc.gaps[index].endFrame == first {
                    doc.gaps[index].endFrame = end
                } else { doc.gaps.append(.init(source: source, startFrame: first, endFrame: end, reason: "inputUnavailable")) }
            }
            doc.securedFrames = end; document = doc
            // Persist changed gaps promptly and at least once per second. Never
            // hide a sidecar write failure behind successful audio appends.
            if end - lastCheckpoint >= 48_000 { try save(); lastCheckpoint = end }
            await gate.release()
        } catch {
            let typed = markFailure(error); _ = await finishSinks()
            if files != nil { do { try save() } catch { _ = markFailure(error) } }
            await release(); await gate.release(); throw typed
        }
    }
    func flush() async throws {
        await gate.acquire()
        do {
            if let failure { throw failure }
            try await primary.flush(); try await secondary?.flush(); try save()
            await gate.release()
        } catch { let typed = markFailure(error); _ = await finishSinks(); await release(); await gate.release(); throw typed }
    }
    func stop() async throws -> AudioRecorderSummary {
        await gate.acquire()
        if case let .completed(summary) = state { await gate.release(); return summary }
        let summary = await finishSinks()
        do { if files != nil { try save() } } catch { _ = markFailure(error) }
        await release()
        if let failure { await gate.release(); throw failure }
        guard let summary else { let error = markFailure(AudioRecorderError(.noAudioSamples)); await gate.release(); throw error }
        state = .completed(summary); continuation.finish()
        await gate.release(); return summary
    }
    private func finishSinks() async -> AudioRecorderSummary? {
        var first: AudioRecorderSummary?
        if primaryStarted {
            primaryStarted = false
            do { first = try await primary.stop() } catch { _ = markFailure(error) }
        }
        if secondaryStarted, let secondary {
            secondaryStarted = false
            do {
                let other = try await secondary.stop()
                if let first, other.writtenFrameCount != first.writtenFrameCount { _ = markFailure(AudioRecorderError(.sequenceDiscontinuity)) }
            } catch { _ = markFailure(error) }
        }
        return first
    }
    private func save() throws {
        guard let files, let document else { throw AudioRecorderError(.invalidLifecycle) }
        try document.validate(at: files.location)
        guard try files.identity(SessionAudioTracks.path) == stamp else { throw AudioFinalizationCode.identityChanged }
        try files.writeJSON(document, SessionAudioTracks.path); stamp = try files.identity(SessionAudioTracks.path)
    }
    @discardableResult private func markFailure(_ error: Error) -> AudioRecorderError {
        if let failure { return failure }
        let code = FinalizationFileAccess.errorCode(error, fallback: .persistence)
        let typed = error as? AudioRecorderError ?? .init(code == .diskFull ? .diskFull : code == .cancelled ? .cancelled : .storageAccess)
        failure = typed; state = .failed(typed.code)
        continuation.yield(.terminalFailure(kind: .fileWriteError, code: typed.code,
            mediaPositionMilliseconds: document.map { UInt64($0.securedFrames / 48) }))
        continuation.finish(); return typed
    }
    private func observeFailure(_ code: AudioRecorderErrorCode) {
        guard !cleanupFinished else { return }
        _ = markFailure(AudioRecorderError(code))
    }
    private func release() async {
        cleanupFinished = true
        let pending = observers; observers.removeAll()
        pending.forEach { $0.cancel() }
        for task in pending { await task.value }
        files = nil
        if let lease { self.lease = nil; await lease.release() }
    }
}
