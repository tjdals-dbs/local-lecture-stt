import Foundation

/// A separate authoritative sidecar. No transcript, audio, metadata or catalog writes.
actor FileSessionBookmarkStore: SessionBookmarkStoring {
    private let roots: StorageRootManager
    private let activity: SessionActivityRegistry
    private let beforeWrite: @Sendable () async throws -> Void
    init(roots: StorageRootManager, activity: SessionActivityRegistry,
         beforeWrite: @escaping @Sendable () async throws -> Void = {}) {
        self.roots = roots; self.activity = activity; self.beforeWrite = beforeWrite
    }
    func load(at location: SessionLocation) async throws -> SessionBookmarkDocument {
        let lease = try await roots.acquireReadLease(to: location.rootID)
        do {
            let files = try FinalizationFileAccess(root: lease.rootURL, location: location, allowMissingRecovery: true)
            _ = try metadata(files)
            let result = try read(files)
            try files.validateDirectories(); await lease.release()
            return result
        } catch { await lease.release(); throw error }
    }
    func change(at location: SessionLocation, access: BookmarkAccess, mutation: BookmarkMutation) async throws -> SessionBookmarkDocument {
        guard let claim = await activity.claimAnnotation(at: location, allowRecording: access == .live) else { throw BookmarkFailure.busy }
        do {
            let lease = try await roots.acquireWriteLease(to: location.rootID)
            do {
                let files = try FinalizationFileAccess(root: lease.rootURL, location: location, allowMissingRecovery: true)
                let m = try metadata(files)
                try checkAccess(m, access: access)
                let stamp = try files.identity(SessionBookmarkDocument.filename)
                let current = try read(files)
                var next = current
                switch mutation {
                case .add(let entry):
                    try entry.validate()
                    if let existing = current.entries.first(where: { $0.id == entry.id }) {
                        guard existing == entry else { throw BookmarkFailure.conflict }
                        // A failed fsync may follow a successful rename. Retry the same
                        // accepted ID without duplicating or moving the bookmark.
                    } else {
                        if access == .savedSession, entry.positionMs > m.activeDurationMs.rawValue { throw BookmarkFailure.invalidPosition }
                        next.entries.append(entry)
                    }
                case .edit(let expected, let kind, let note):
                    guard SessionBookmark.validNote(note) else { throw BookmarkFailure.invalidNote }
                    guard let index = next.entries.firstIndex(where: { $0.id == expected.id }) else { throw BookmarkFailure.conflict }
                    var updated = expected; updated.kind = kind; updated.note = note
                    guard next.entries[index] == expected || next.entries[index] == updated else { throw BookmarkFailure.conflict }
                    next.entries[index] = updated
                case .delete(let expected):
                    if let index = next.entries.firstIndex(where: { $0.id == expected.id }) {
                        guard next.entries[index] == expected else { throw BookmarkFailure.conflict }
                        next.entries.remove(at: index)
                    }
                }
                if next != current {
                    guard next.revision < Int64.max else { throw BookmarkFailure.invalidDocument }
                    next.revision += 1
                }
                try next.validate(sessionID: location.sessionID)
                let bytes = try JSONEncoder().encode(next)
                guard bytes.count <= 16 * 1024 * 1024 else { throw BookmarkFailure.persistence }
                try await beforeWrite()
                try Task.checkCancellation()
                // Neither root replacement nor an external edit during the await can
                // redirect publication or turn a stale read into a successful update.
                guard try files.identity(SessionBookmarkDocument.filename) == stamp else { throw BookmarkFailure.conflict }
                try checkAccess(metadata(files), access: access)
                try files.writeData(bytes, SessionBookmarkDocument.filename)
                await lease.release(); await activity.release(claim)
                return next
            } catch { await lease.release(); throw error }
        } catch { await activity.release(claim); throw error }
    }
    private func metadata(_ files: FinalizationFileAccess) throws -> SessionMetadataDocument {
        let m = try files.readJSON(SessionMetadataDocument.self, "metadata.json")
        guard m.sessionId == files.location.sessionID else { throw BookmarkFailure.conflict }
        return m
    }
    private func checkAccess(_ m: SessionMetadataDocument, access: BookmarkAccess) throws {
        if access == .savedSession {
            guard [.completed, .interrupted].contains(m.status), [.completed, .interrupted].contains(m.captureOutcome) else {
                throw BookmarkFailure.busy
            }
        } else if m.status == .preparing { throw BookmarkFailure.busy }
    }
    private func read(_ files: FinalizationFileAccess) throws -> SessionBookmarkDocument {
        guard try files.identity(SessionBookmarkDocument.filename) != nil else { return .init(sessionID: files.location.sessionID) }
        let value = try files.readJSON(SessionBookmarkDocument.self, SessionBookmarkDocument.filename)
        try value.validate(sessionID: files.location.sessionID)
        return value
    }
}
