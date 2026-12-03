import Foundation

enum BookmarkAccess: String, Codable, Sendable { case live, savedSession }
struct RecordingBookmarkPoint: Codable, Sendable, Equatable {
    let location: SessionLocation
    let positionMs: Int64
}
enum BookmarkMutation: Codable, Sendable, Equatable {
    case add(SessionBookmark)
    case edit(expected: SessionBookmark, kind: SessionBookmarkKind, note: String)
    case delete(expected: SessionBookmark)
}
protocol SessionBookmarkStoring: Sendable {
    func load(at location: SessionLocation) async throws -> SessionBookmarkDocument
    func change(at location: SessionLocation, access: BookmarkAccess, mutation: BookmarkMutation) async throws -> SessionBookmarkDocument
}
