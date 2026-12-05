import Foundation

enum FileAudioTracks {
    static func read(_ files: FinalizationFileAccess) throws -> SessionAudioTracks? {
        guard try files.identity(SessionAudioTracks.path) != nil else { return nil }
        let value = try files.readJSON(SessionAudioTracks.self, SessionAudioTracks.path)
        try value.validate(at: files.location)
        return value
    }
    static func path(_ source: RecordingAudioSource?, files: FinalizationFileAccess) throws -> String {
        let tracks = try read(files)
        guard let source else { return "audio.m4a" }
        guard let tracks else {
            guard source == .microphone else { throw SessionDetailFailure.unavailable }
            return "audio.m4a"
        }
        if source != tracks.configuration.transcriptionSource, !tracks.additionalAudioFinalized { throw SessionDetailFailure.notFinalized }
        return try tracks.configuration.path(for: source)
    }

    static func finalizedEvidence(_ files: FinalizationFileAccess) throws -> SessionAudioTracksEvidence {
        let manifest = try files.identity(SessionAudioTracks.path)
        guard let tracks = try read(files) else {
            guard manifest == nil else { throw AudioFinalizationCode.identityChanged }
            return .init(location: files.location, files: [], absentPaths: [SessionAudioTracks.path])
        }
        let manifestHash = try files.fingerprint(SessionAudioTracks.path)
        guard let manifest else { throw AudioFinalizationCode.identityChanged }
        try files.verify(manifest)
        var pinned = [manifestHash], absent: [String] = []
        if let secondary = tracks.configuration.secondarySource {
            guard tracks.additionalAudioFinalized else { throw AudioFinalizationCode.completionEvidence }
            let canonical = try files.fingerprint(secondary.secondaryPath)
            guard canonical.sha256 == tracks.secondarySHA256 else { throw AudioFinalizationCode.canonicalConflict }
            pinned.append(canonical)
            let recovery = "recovery/" + secondary.recoveryName
            if let original = try files.identity(recovery) { pinned.append(original) }
            else { absent.append(recovery) }
        }
        let evidence = SessionAudioTracksEvidence(location: files.location, files: pinned, absentPaths: absent)
        try verify(evidence, files: files)
        return evidence
    }

    static func verify(_ evidence: SessionAudioTracksEvidence, files: FinalizationFileAccess, contents: Bool = false) throws {
        guard evidence.location == files.location else { throw AudioFinalizationCode.identityChanged }
        for value in evidence.files { try files.verify(value, contents: contents && !value.sha256.isEmpty) }
        for path in evidence.absentPaths {
            guard try files.identity(path) == nil else { throw AudioFinalizationCode.identityChanged }
        }
    }
}

struct FileSeparatedAudioFinalizer: SessionAudioTracksFinalizing {
    let roots: StorageRootManager
    var media: any FinalizationMediaProcessing = AVFoundationFinalizationMedia()
    @discardableResult
    func finalize(at location: SessionLocation, control: AudioFinalizationControl) async throws -> SessionAudioTracksEvidence {
        let lease = try await roots.acquireReadLease(to: location.rootID)
        var writeLease: StorageRootWriteLease?
        do {
            let files = try FinalizationFileAccess(root: lease.rootURL, location: location, allowMissingRecovery: true)
            if var tracks = try FileAudioTracks.read(files), let source = tracks.configuration.secondarySource {
                let manifest = try files.fingerprint(SessionAudioTracks.path)
                let metadataStamp = try files.fingerprint("metadata.json")
                let metadata = try files.readJSON(SessionMetadataDocument.self, "metadata.json")
                guard metadata.sessionId == location.sessionID,
                      [.completed, .interrupted].contains(metadata.captureOutcome),
                      ![.preparing, .recording].contains(metadata.status) else { throw AudioFinalizationCode.captureNotSettled }
                let canonical = source.secondaryPath
                if tracks.additionalAudioFinalized {
                    let canonicalStamp = try files.fingerprint(canonical)
                    guard let expected = tracks.secondarySHA256,
                          canonicalStamp.sha256 == expected else { throw AudioFinalizationCode.canonicalConflict }
                    _ = try await media.inspect(files.url(canonical), requiresM4A: true, control: control)
                    try files.verify(canonicalStamp, contents: true)
                    try files.verify(manifest); try files.verify(metadataStamp)
                } else {
                    writeLease = try await roots.acquireWriteLease(to: location.rootID)
                    try files.verify(manifest); try files.verify(metadataStamp); try control.check()
                    let recovery = "recovery/" + source.recoveryName
                    let original = try files.fingerprint(recovery)
                    let report = try await media.inspect(files.url(recovery), requiresM4A: false, control: control)
                    try files.verify(original); try files.verify(manifest); try files.verify(metadataStamp)
                    // A process may stop between independent fragment commits. Do
                    // not publish a fully synchronized session from unequal tails.
                    let primaryPath = try files.identity("audio.m4a") == nil ? FinalizationFileAccess.source : "audio.m4a"
                    let primaryStamp = try files.fingerprint(primaryPath)
                    let primary = try await media.inspect(files.url(primaryPath), requiresM4A: primaryPath == "audio.m4a", control: control)
                    try files.verify(primaryStamp); try files.verify(original); try files.verify(manifest); try files.verify(metadataStamp)
                    guard abs(primary.durationSeconds - report.durationSeconds) <= AudioFinalizationPolicy.durationToleranceSeconds else {
                        throw AudioFinalizationCode.canonicalConflict
                    }
                    if try files.identity(canonical) == nil {
                        // Each attempt gets a new staging name. Failed or interrupted
                        // attempts are never deleted to make a retry appear successful.
                        let staging = "\(source.rawValue)-\(UUID().uuidString.lowercased()).finalizing.m4a"
                        let owner = try FinalizationMediaFiles(source: files, destination: files, expectedSource: original,
                            destinationPath: staging, sourcePath: recovery)
                        try await media.remux(owner, control: control)
                        try control.check(); try owner.validate(); try files.verify(manifest)
                        let candidate = try await media.inspect(files.url(staging), requiresM4A: true, control: control)
                        try owner.validate()
                        try match(candidate, report)
                        try files.sync(staging); try files.verify(original); try files.verify(primaryStamp)
                        try files.verify(manifest); try files.verify(metadataStamp); try control.check()
                        try files.moveExclusive(staging, to: canonical, expected: files.fingerprint(staging))
                    }
                    let canonicalStamp = try files.fingerprint(canonical)
                    let candidate = try await media.inspect(files.url(canonical), requiresM4A: true, control: control)
                    try files.verify(canonicalStamp, contents: true)
                    try match(candidate, report)
                    try files.verify(original); try files.verify(primaryStamp)
                    try files.verify(manifest); try files.verify(metadataStamp); try control.check()
                    tracks.secondarySHA256 = canonicalStamp.sha256
                    tracks.additionalAudioFinalized = true
                    try files.writeJSON(tracks, SessionAudioTracks.path)
                }
            }
            let evidence = try FileAudioTracks.finalizedEvidence(files)
            try control.check(); await writeLease?.release()
            try FileAudioTracks.verify(evidence, files: files)
            await lease.release()
            return evidence
        } catch { await writeLease?.release(); await lease.release(); throw error }
    }
    private func match(_ a: AudioMediaReport, _ b: AudioMediaReport) throws {
        guard a.payloadSHA256 == b.payloadSHA256, a.packetCount == b.packetCount,
              abs(a.durationSeconds - b.durationSeconds) <= AudioFinalizationPolicy.durationToleranceSeconds else {
            throw AudioFinalizationCode.canonicalConflict
        }
    }
}
