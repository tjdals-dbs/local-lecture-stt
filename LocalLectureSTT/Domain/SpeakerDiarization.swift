import Foundation

/// Speaker IDs are anonymous, local to one analysis, and ordered by first appearance.
struct SpeakerTurn: Codable, Sendable, Equatable {
    let speaker: String
    let startMs: Int64
    let endMs: Int64
}
struct SessionSpeaker: Codable, Sendable, Equatable, Identifiable {
    let id: String
    var name: String
}
struct SpeakerOverride: Codable, Sendable, Equatable {
    let segmentID: TranscriptSegmentID
    let startMs: Int64
    let endMs: Int64
    /// nil is an explicit unknown assignment; absence of an override means automatic.
    var speakerID: String?
}
enum SpeakerLabel: Equatable, Sendable {
    case speaker(String), multiple, unknown
}
enum DiarizationFailure: String, Error, Codable, Sendable {
    case invalidResult, conflict, modelUnavailable, inference, persistence
}
struct SpeakerAnalysis: Codable, Sendable, Equatable, Identifiable {
    enum State: String, Codable, Sendable { case processing, complete, cancelled, failed }
    let schemaVersion: Int
    let id: UUID
    let sessionID: SessionID
    let createdAt: Date
    let engine: EngineIdentity
    let model: ModelIdentity
    let sourceSHA256: String
    let durationMs: Int64
    var state: State
    var speakers: [SessionSpeaker]
    var turns: [SpeakerTurn]
    var overrides: [SpeakerOverride]
    var revision: Int64
    var failure: DiarizationFailure?
    var filename: String { "speakers-\(id.uuidString.lowercased()).json" }

    func validate(at location: SessionLocation, name: String) throws {
        guard schemaVersion == 1, sessionID == location.sessionID, name == filename,
              durationMs > 0, createdAt.timeIntervalSince1970.isFinite, revision >= 0,
              sourceSHA256.count == 64, sourceSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              speakers.count <= 1024, turns.count <= 100_000, overrides.count <= 100_000,
              Set(speakers.map(\.id)).count == speakers.count,
              Set(overrides.map(\.segmentID)).count == overrides.count,
              speakers.enumerated().allSatisfy({ $0.element.id == Self.identifier($0.offset) && Self.validName($0.element.name) }),
              turns.allSatisfy({ t in t.startMs >= 0 && t.endMs > t.startMs && t.endMs <= durationMs && speakers.contains(where: { $0.id == t.speaker }) }),
              zip(turns, turns.dropFirst()).allSatisfy({ $0.startMs <= $1.startMs }),
              overrides.allSatisfy({ o in o.startMs >= 0 && o.endMs >= o.startMs && o.endMs <= durationMs && (o.speakerID == nil || speakers.contains(where: { $0.id == o.speakerID })) }),
              (state == .failed) == (failure != nil),
              state == .complete || (turns.isEmpty && speakers.isEmpty && overrides.isEmpty) else {
            throw DiarizationFailure.invalidResult
        }
    }
    static func validName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.count <= 80 &&
        !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    static func identifier(_ index: Int) -> String {
        var value = index + 1, result = ""
        repeat { value -= 1; result = String(UnicodeScalar(65 + value % 26)!) + result; value /= 26 } while value > 0
        return result
    }
    mutating func complete(with raw: [SpeakerTurn]) throws {
        guard raw.count <= 100_000, raw.allSatisfy({ !$0.speaker.isEmpty && $0.speaker.utf8.count <= 256 && $0.startMs >= 0 && $0.endMs > $0.startMs && $0.endMs <= durationMs }) else {
            throw DiarizationFailure.invalidResult
        }
        let ordered = raw.sorted { ($0.startMs, $0.endMs, $0.speaker) < ($1.startMs, $1.endMs, $1.speaker) }
        var identities: [String: String] = [:]
        var mapped: [SpeakerTurn] = []
        for turn in ordered {
            if identities[turn.speaker] == nil { identities[turn.speaker] = Self.identifier(identities.count) }
            mapped.append(.init(speaker: identities[turn.speaker]!, startMs: turn.startMs, endMs: turn.endMs))
        }
        guard identities.count <= 1024 else { throw DiarizationFailure.invalidResult }
        speakers = (0..<identities.count).map { .init(id: Self.identifier($0), name: "화자 \(Self.identifier($0))") }
        turns = mapped; state = .complete; failure = nil
    }
    func label(for segment: TranscriptSegment) -> SpeakerLabel {
        guard state == .complete else { return .unknown }
        let start = segment.startMs.rawValue, end = segment.endMs.rawValue
        if let manual = overrides.first(where: { $0.segmentID == segment.id && $0.startMs == start && $0.endMs == end }) {
            return manual.speakerID.map(SpeakerLabel.speaker) ?? .unknown
        }
        guard end > start else { return .unknown }
        let matches = turns.filter { $0.startMs < end && $0.endMs > start }
        let ids = Set(matches.map(\.speaker))
        guard ids.count <= 1 else { return .multiple }
        guard let id = ids.first else { return .unknown }
        // Union coverage, not sum: overlapping turns cannot fabricate coverage.
        var covered: Int64 = 0, cursor = start
        for turn in matches {
            let from = max(cursor, max(start, turn.startMs)), to = min(end, turn.endMs)
            if to > from { covered += to - from; cursor = to }
        }
        return covered >= (end - start) / 2 + (end - start) % 2 ? .speaker(id) : .unknown
    }
}
