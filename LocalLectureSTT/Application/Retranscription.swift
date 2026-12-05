import Foundation

enum RetranscriptionState: String, Codable, Sendable { case processing, complete, cancelled, failed }
struct RetranscriptionRun: Codable, Sendable, Equatable, Identifiable {
    let schemaVersion: Int
    let id: UUID
    let sessionID: SessionID
    let createdAt: Date
    let session: STTSessionConfiguration
    let modelSettings: SessionModelSettings
    let sourceSHA256: String
    let durationMs: Int64
    var processedMs: Int64
    var state: RetranscriptionState
    var segments: [TranscriptSegment]
    var failure: String?
    var selection: RetranscriptionSelection? = nil
    var baseTranscriptSHA256: String? = nil
    var audioSource: RecordingAudioSource? = nil
    var totalMs: Int64 { selection.map { $0.effective.end - $0.effective.start } ?? durationMs }
    var stem: String { "retranscript-\(id.uuidString.lowercased())" }
    static func id(from name: String) -> UUID? {
        guard name.hasPrefix("retranscript-"), name.hasSuffix(".json") else { return nil }
        return UUID(uuidString: String(name.dropFirst(13).dropLast(5)))
    }
    func validate(at location: SessionLocation, name: String) throws {
        guard schemaVersion == 1, name == stem + ".json", Self.id(from: name) == id, sessionID == location.sessionID,
              session.sessionID == sessionID, session.model.options == modelSettings.inference,
              modelSettings.decodingStrategy == session.model.options.quality.strategy.provenance,
              sourceSHA256.count == 64, durationMs > 0, processedMs >= 0, processedMs <= totalMs,
              state != .complete || processedMs == totalMs,
              baseTranscriptSHA256.map({ $0.count == 64 }) ?? true else { throw STTEngineError(.invalidResponse) }
        if let selection {
            guard baseTranscriptSHA256 != nil, selection.requested.end <= durationMs,
                  selection.effective.end <= durationMs, selection.effective.start <= selection.requested.start,
                  selection.effective.end >= selection.requested.end,
                  Set(selection.segmentIDs).count == selection.segmentIDs.count,
                  selection.explicitlySelectedSegmentIDs.map({ ids in
                      !ids.isEmpty && Set(ids).count == ids.count && Set(ids).isSubset(of: Set(selection.segmentIDs))
                  }) ?? true,
                  segments.allSatisfy({ $0.startMs.rawValue >= selection.effective.start && $0.endMs.rawValue <= selection.effective.end }) else {
                throw STTEngineError(.invalidResponse)
            }
        }
        try TranscriptCanonical.validate(TranscriptDocument(sessionId: sessionID, segments: segments),
                                         sessionID: sessionID, duration: .init(durationMs))
    }
}
struct TranscriptBackup: Sendable, Identifiable {
    let id: UUID
    let document: TranscriptDocument
    var name: String { "transcript-before-\(id.uuidString.lowercased()).json" }
}
struct RetranscriptionHistory: Sendable {
    let runs: [RetranscriptionRun]
    let unreadable: [String]
    var backups: [TranscriptBackup] = []
}
protocol Retranscribing: Sendable {
    func history(at location: SessionLocation) async throws -> RetranscriptionHistory
    func run(at location: SessionLocation, model: RecordingSpeechModel, language: LanguageMode,
             selection: RetranscriptionSelection?,
             progress: @escaping @Sendable (RetranscriptionRun) async -> Void) async throws -> RetranscriptionRun
    func run(at location: SessionLocation, model: RecordingSpeechModel, language: LanguageMode,
             selection: RetranscriptionSelection?, audioSource: RecordingAudioSource?,
             progress: @escaping @Sendable (RetranscriptionRun) async -> Void) async throws -> RetranscriptionRun
    func apply(_ run: RetranscriptionRun, at location: SessionLocation) async throws
    func reveal(_ run: RetranscriptionRun, at location: SessionLocation) async throws
}

extension Retranscribing {
    func run(at location: SessionLocation, model: RecordingSpeechModel, language: LanguageMode,
             selection: RetranscriptionSelection?, audioSource: RecordingAudioSource?,
             progress: @escaping @Sendable (RetranscriptionRun) async -> Void) async throws -> RetranscriptionRun {
        guard audioSource == nil || audioSource == .microphone else { throw SessionDetailFailure.unavailable }
        return try await run(at: location, model: model, language: language, selection: selection, progress: progress)
    }
    func run(at location: SessionLocation, model: RecordingSpeechModel, language: LanguageMode,
             progress: @escaping @Sendable (RetranscriptionRun) async -> Void) async throws -> RetranscriptionRun {
        try await run(at: location, model: model, language: language, selection: nil, progress: progress)
    }
}

/// One continuous interval. Close over both time overlap and display order:
/// T18 deliberately permits overlapping and non-monotonic segment timestamps.
struct RetranscriptionSelection: Codable, Sendable, Equatable {
    let requested: SpeechRecoveryRange
    let effective: SpeechRecoveryRange
    let segmentIDs: [TranscriptSegmentID]
    // Absent in time-input and legacy selections. These seeds retain checked
    // zero-duration endpoint rows without making all time ranges end-inclusive.
    var explicitlySelectedSegmentIDs: [TranscriptSegmentID]? = nil

    static func resolve(_ requested: SpeechRecoveryRange, in document: TranscriptDocument,
                        duration: Int64, explicitlySelectedSegmentIDs: [TranscriptSegmentID]? = nil) throws -> Self {
        try TranscriptCanonical.validate(document, sessionID: document.sessionId, duration: .init(duration))
        guard requested.end <= duration else { throw STTEngineError(.invalidInput) }
        let explicitIDs = Set(explicitlySelectedSegmentIDs ?? [])
        guard explicitIDs.count == (explicitlySelectedSegmentIDs?.count ?? 0) else { throw STTEngineError(.invalidInput) }
        let explicitIndices = document.segments.indices.filter { explicitIDs.contains(document.segments[$0].id) }
        guard explicitIndices.count == explicitIDs.count, explicitIndices.allSatisfy({
            document.segments[$0].startMs.rawValue >= requested.start && document.segments[$0].endMs.rawValue <= requested.end
        }) else { throw STTEngineError(.invalidInput) }
        var start = requested.start, end = requested.end
        var indices = Set(explicitIndices)
        while true {
            let previous = indices, previousStart = start, previousEnd = end
            for (i, s) in document.segments.enumerated() {
                let a = s.startMs.rawValue, b = s.endMs.rawValue
                if (a < end && b > start) || (a == b && a >= start && (a < end || end == duration && a == end)) {
                    indices.insert(i)
                }
            }
            if let first = indices.min(), let last = indices.max() {
                indices.formUnion(first...last)
                for i in first...last {
                    start = min(start, document.segments[i].startMs.rawValue)
                    end = max(end, document.segments[i].endMs.rawValue)
                }
            }
            if indices == previous && start == previousStart && end == previousEnd { break }
        }
        return .init(requested: requested, effective: try .init(start, end),
                     segmentIDs: indices.sorted().map { document.segments[$0].id },
                     explicitlySelectedSegmentIDs: explicitIDs.isEmpty ? nil : explicitIndices.map { document.segments[$0].id })
    }

    func replacing(in original: TranscriptDocument, with segments: [TranscriptSegment]) throws -> [TranscriptSegment] {
        let selected = Set(segmentIDs)
        var result = original.segments
        let insertion: Int
        if let first = result.firstIndex(where: { selected.contains($0.id) }) {
            insertion = first
            result.removeAll { selected.contains($0.id) }
        } else {
            insertion = result.firstIndex(where: { $0.startMs.rawValue >= effective.end }) ?? result.count
        }
        result.insert(contentsOf: segments, at: insertion)
        return try result.enumerated().map { i, s in
            try TranscriptSegment(id: s.id, sequence: .init(Int64(i)), startMs: s.startMs, endMs: s.endMs,
                                  originalText: s.originalText, text: s.text, language: s.language)
        }
    }
}
