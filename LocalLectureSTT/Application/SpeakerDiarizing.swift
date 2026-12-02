import Foundation

struct SpeakerAnalysisHistory: Sendable {
    var analyses: [SpeakerAnalysis] = []
    var unreadable: [String] = []
}
enum SpeakerAnalysisEdit: Sendable {
    case rename(id: String, name: String)
    case assign(segment: TranscriptSegment, speakerID: String?)
    case automatic(segment: TranscriptSegment)
}
/// No inference library, Core ML, audio URL or storage handle crosses this boundary.
protocol SpeakerDiarizing: Sendable {
    func history(at location: SessionLocation) async throws -> SpeakerAnalysisHistory
    func analyze(at location: SessionLocation, model: ModelPackageDescriptor) async throws -> SpeakerAnalysis
    func edit(at location: SessionLocation, expected: SpeakerAnalysis, change: SpeakerAnalysisEdit) async throws -> SpeakerAnalysis
}
