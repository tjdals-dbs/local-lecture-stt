import Foundation

enum SessionBookmarkKind: String, Codable, Sendable, CaseIterable {
    case important, question, replay
    var title: String {
        switch self { case .important: "중요"; case .question: "질문"; case .replay: "다시 듣기" }
    }
}

struct SessionBookmark: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let positionMs: Int64
    let createdAt: Date
    var kind: SessionBookmarkKind
    var note: String

    init(id: UUID = UUID(), positionMs: Int64, createdAt: Date = Date(),
         kind: SessionBookmarkKind = .important, note: String = "") {
        self.id = id; self.positionMs = positionMs; self.createdAt = createdAt
        self.kind = kind; self.note = note
    }
    var playbackStartMs: Int64 { positionMs > 5_000 ? positionMs - 5_000 : 0 }
    static func validNote(_ note: String) -> Bool { note.count <= 4_000 && !note.contains("\0") }
    func validate() throws {
        guard positionMs >= 0, createdAt.timeIntervalSince1970.isFinite else { throw BookmarkFailure.invalidPosition }
        guard Self.validNote(note) else { throw BookmarkFailure.invalidNote }
    }
}

struct SessionBookmarkDocument: Codable, Sendable, Equatable {
    static let filename = "bookmarks.json"
    var schemaVersion = 1
    let sessionID: SessionID
    var revision: Int64 = 0
    var entries: [SessionBookmark] = []
    func validate(sessionID expected: SessionID) throws {
        guard schemaVersion == 1 else { throw BookmarkFailure.unsupportedSchema }
        guard sessionID == expected, revision >= 0, Set(entries.map(\.id)).count == entries.count else {
            throw BookmarkFailure.invalidDocument
        }
        try entries.forEach { try $0.validate() }
    }
    var ordered: [SessionBookmark] {
        entries.sorted { ($0.positionMs, $0.createdAt, $0.id.uuidString) < ($1.positionMs, $1.createdAt, $1.id.uuidString) }
    }
}

enum BookmarkFailure: String, Error, Codable, Sendable {
    case unavailable, busy, invalidPosition, invalidNote, invalidDocument, unsupportedSchema, conflict, persistence
}
