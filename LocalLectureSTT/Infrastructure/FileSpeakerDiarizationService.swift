import CryptoKit
import Foundation

actor FileSpeakerDiarizationService: SpeakerDiarizing {
    let roots: StorageRootManager
    let activity: SessionActivityRegistry
    let backend: any SpeakerAudioBackend
    let beforeWrite: @Sendable (SpeakerAnalysis) throws -> Void
    init(roots: StorageRootManager, activity: SessionActivityRegistry, backend: any SpeakerAudioBackend,
         beforeWrite: @escaping @Sendable (SpeakerAnalysis) throws -> Void = { _ in }) {
        self.roots = roots; self.activity = activity; self.backend = backend; self.beforeWrite = beforeWrite
    }
    func history(at location: SessionLocation) async throws -> SpeakerAnalysisHistory {
        let lease = try await roots.acquireReadLease(to: location.rootID)
        do {
            let files = try FinalizationFileAccess(root: lease.rootURL, location: location, allowMissingRecovery: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: files.directory.path)
                .filter { $0.hasPrefix("speakers-") && $0.hasSuffix(".json") }.sorted()
            var result = SpeakerAnalysisHistory()
            if !names.isEmpty {
                let audio = try files.fingerprint("audio.m4a")
                let metadata = try files.readJSON(SessionMetadataDocument.self, "metadata.json")
                for name in names {
                    do {
                        let value = try files.readJSON(SpeakerAnalysis.self, name)
                        try value.validate(at: location, name: name)
                        guard value.sourceSHA256 == audio.sha256, value.durationMs == metadata.activeDurationMs.rawValue else {
                            throw DiarizationFailure.conflict
                        }
                        result.analyses.append(value)
                    } catch { result.unreadable.append(name) }
                }
                try files.verify(audio)
            }
            try files.validateDirectories(); await lease.release()
            result.analyses.sort { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
            return result
        } catch { await lease.release(); throw error }
    }
    func analyze(at location: SessionLocation, model: ModelPackageDescriptor) async throws -> SpeakerAnalysis {
        guard let claim = await activity.claimDiarization(at: location) else { throw SessionDetailFailure.busy }
        do {
            let lease = try await roots.acquireWriteLease(to: location.rootID)
            do {
                let files = try FinalizationFileAccess(root: lease.rootURL, location: location, allowMissingRecovery: true)
                let result = try await process(files, model: model)
                await lease.release(); await activity.release(claim)
                return result
            } catch { await lease.release(); throw error }
        } catch { await activity.release(claim); throw error }
    }
    private func finalized(_ files: FinalizationFileAccess) throws -> SessionMetadataDocument {
        let m = try files.readJSON(SessionMetadataDocument.self, "metadata.json")
        let c = try files.readJSON(FinalizationCheckpointDocument.self, FinalizationFileAccess.checkpoint)
        guard m.sessionId == files.location.sessionID, c.sessionId == m.sessionId,
              c.completedSteps.contains(.metadataCompleted), [.completed, .interrupted].contains(m.status),
              [.completed, .interrupted].contains(m.captureOutcome), m.activeDurationMs.rawValue > 0 else {
            throw SessionDetailFailure.notFinalized
        }
        if try files.identity(SpeechRecoveryDocument.path) != nil {
            let r = try files.readJSON(SpeechRecoveryDocument.self, SpeechRecoveryDocument.path)
            try r.validate(metadata: m)
            guard !r.summary.requiresWork else { throw SessionDetailFailure.notFinalized }
        } else if m.transcript.recovery != nil { throw SessionDetailFailure.notFinalized }
        return m
    }
    private func process(_ files: FinalizationFileAccess, model: ModelPackageDescriptor) async throws -> SpeakerAnalysis {
        try Task.checkCancellation()
        let metadataStamp = try files.fingerprint("metadata.json")
        let metadata = try finalized(files)
        let audio = try files.fingerprint("audio.m4a")
        var value = SpeakerAnalysis(schemaVersion: 1, id: UUID(), sessionID: metadata.sessionId, createdAt: Date(),
            engine: model.engine, model: model.model, sourceSHA256: audio.sha256, durationMs: metadata.activeDurationMs.rawValue,
            state: .processing, speakers: [], turns: [], overrides: [], revision: 0)
        var owned: FinalizationFileEvidence?
        func save() throws {
            try write(value, files: files) {
                try files.verify(audio); try files.verify(metadataStamp)
                guard try files.identity(value.filename) == owned else { throw DiarizationFailure.conflict }
            }
            owned = try files.identity(value.filename)
        }
        try save()
        // A private immutable snapshot prevents a path replacement from redirecting the decoder.
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stt-speaker-audio-" + UUID().uuidString)
        var created = false
        do {
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]); created = true
            let path = temp.appendingPathComponent("audio.m4a")
            guard FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw DiarizationFailure.persistence }
            let handle = try FileHandle(forWritingTo: path)
            do {
                var hash = SHA256()
                try files.readChunks("audio.m4a") { bytes in
                    try Task.checkCancellation(); hash.update(data: bytes); try handle.write(contentsOf: bytes)
                }
                try handle.close()
                guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == audio.sha256 else { throw DiarizationFailure.conflict }
            } catch { try? handle.close(); throw error }
            let turns = try await backend.analyze(audio: path, durationMs: value.durationMs, model: model)
            try Task.checkCancellation(); try value.complete(with: turns)
            try FileManager.default.removeItem(at: temp); created = false
        } catch {
            var failure = error
            if created {
                do { try FileManager.default.removeItem(at: temp) }
                catch { failure = DiarizationFailure.persistence }
            }
            value.state = failure is CancellationError ? .cancelled : .failed
            value.failure = value.state == .cancelled ? nil : (failure as? DiarizationFailure ?? .inference)
            value.turns = []; value.speakers = []; value.overrides = []
        }
        // Even cancellation must durably settle before ownership/scope is released.
        try save()
        return value
    }
    func edit(at location: SessionLocation, expected: SpeakerAnalysis, change: SpeakerAnalysisEdit) async throws -> SpeakerAnalysis {
        guard let claim = await activity.claimUserOperation(at: location) else { throw SessionDetailFailure.busy }
        do {
            let lease = try await roots.acquireWriteLease(to: location.rootID)
            do {
                let files = try FinalizationFileAccess(root: lease.rootURL, location: location, allowMissingRecovery: true)
                let metadataStamp = try files.fingerprint("metadata.json")
                let metadata = try finalized(files)
                let stamp = try files.fingerprint(expected.filename), audio = try files.fingerprint("audio.m4a")
                let current = try files.readJSON(SpeakerAnalysis.self, expected.filename)
                try current.validate(at: location, name: expected.filename)
                guard current == expected, current.state == .complete, current.sourceSHA256 == audio.sha256,
                      current.durationMs == metadata.activeDurationMs.rawValue, current.revision < Int64.max else { throw DiarizationFailure.conflict }
                var value = current
                var transcriptStamp: FinalizationFileEvidence?
                var tracksStamp: FinalizationFileEvidence?
                var checksTracks = false
                switch change {
                case .rename(let id, let name):
                    guard SpeakerAnalysis.validName(name), let index = value.speakers.firstIndex(where: { $0.id == id }) else { throw DiarizationFailure.invalidResult }
                    value.speakers[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                case .assign(let segment, _), .automatic(let segment):
                    transcriptStamp = try files.fingerprint("transcript.json")
                    let transcript = try files.readJSON(TranscriptDocument.self, "transcript.json")
                    try TranscriptCanonical.validate(transcript, sessionID: location.sessionID, duration: metadata.activeDurationMs)
                    guard transcript.segments.contains(segment) else { throw DiarizationFailure.conflict }
                    tracksStamp = try files.identity(SessionAudioTracks.path); checksTracks = true
                    let primary = try FileAudioTracks.read(files)?.configuration.transcriptionSource ?? .microphone
                    guard transcript.usesRecordingSource(for: segment, recordingSource: primary) else { throw DiarizationFailure.conflict }
                    value.overrides.removeAll { $0.segmentID == segment.id }
                    if case .assign(_, let id) = change {
                        guard id == nil || value.speakers.contains(where: { $0.id == id }) else { throw DiarizationFailure.invalidResult }
                        value.overrides.append(.init(segmentID: segment.id, startMs: segment.startMs.rawValue, endMs: segment.endMs.rawValue, speakerID: id))
                    }
                }
                value.revision += 1
                try write(value, files: files) {
                    try files.verify(stamp); try files.verify(audio); try files.verify(metadataStamp)
                    if let transcriptStamp { try files.verify(transcriptStamp) }
                    if checksTracks, try files.identity(SessionAudioTracks.path) != tracksStamp { throw DiarizationFailure.conflict }
                }
                await lease.release(); await activity.release(claim)
                return value
            } catch { await lease.release(); throw error }
        } catch { await activity.release(claim); throw error }
    }
    private func write(_ value: SpeakerAnalysis, files: FinalizationFileAccess, validateSource: () throws -> Void) throws {
        try value.validate(at: files.location, name: value.filename)
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= 16 * 1024 * 1024 else { throw DiarizationFailure.persistence }
        try validateSource()
        try beforeWrite(value)
        try validateSource()
        try files.writeData(bytes, value.filename)
    }
}
