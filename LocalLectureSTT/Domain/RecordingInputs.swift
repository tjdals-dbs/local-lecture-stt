import Foundation

enum RecordingAudioSource: String, Codable, Sendable, CaseIterable, Identifiable {
    case microphone, systemAudio
    var id: Self { self }
    var label: String { self == .microphone ? "마이크" : "시스템 오디오" }
    var secondaryPath: String { self == .microphone ? "audio.microphone.m4a" : "audio.system.m4a" }
    var recoveryName: String { self == .microphone ? "audio.microphone.mov" : "audio.system.mov" }
}

enum RecordingInputMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case microphone, systemAudio, both
    var id: Self { self }
    var label: String { switch self { case .microphone: "마이크만"; case .systemAudio: "시스템 오디오만"; case .both: "시스템 + 마이크 (분리 저장)" } }
    var sources: [RecordingAudioSource] {
        switch self { case .microphone: [.microphone]; case .systemAudio: [.systemAudio]; case .both: [.systemAudio, .microphone] }
    }
}

struct SystemAudioApplication: Codable, Sendable, Equatable, Identifiable {
    let processID: Int32
    let bundleID: String
    let name: String
    var id: Int32 { processID }
}

struct RecordingInputConfiguration: Codable, Sendable, Equatable {
    var mode: RecordingInputMode = .microphone
    /// nil means the whole system, excluding this app. Never a tab identifier.
    var application: SystemAudioApplication? = nil
    var transcriptionSource: RecordingAudioSource = .microphone
    static let microphone = Self()
    var secondarySource: RecordingAudioSource? { mode.sources.first { $0 != transcriptionSource } }
    func validate() throws {
        guard mode.sources.contains(transcriptionSource), mode != .microphone || application == nil,
              application.map({ $0.processID > 0 && !$0.name.isEmpty && !$0.bundleID.isEmpty }) ?? true else {
            throw CaptureError(.invalidInputConfiguration)
        }
    }
    func path(for source: RecordingAudioSource) throws -> String {
        try validate()
        guard mode.sources.contains(source) else { throw CaptureError(.invalidInputConfiguration) }
        return source == transcriptionSource ? "audio.m4a" : source.secondaryPath
    }
}

struct AudioInputGap: Codable, Sendable, Equatable {
    let source: RecordingAudioSource
    var startFrame: Int64
    var endFrame: Int64
    var reason: String
}

struct SessionAudioTracks: Codable, Sendable, Equatable {
    static let path = "audio-tracks.json"
    var schemaVersion = 1
    let sessionID: SessionID
    let configuration: RecordingInputConfiguration
    var securedFrames: Int64 = 0
    var additionalAudioFinalized = false
    var secondarySHA256: String? = nil
    var gaps: [AudioInputGap] = []
    func validate(at location: SessionLocation) throws {
        guard schemaVersion == 1 else { throw AudioFinalizationCode.unsupportedSchema }
        try configuration.validate()
        let validHash = secondarySHA256.map { $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } } ?? false
        guard sessionID == location.sessionID, securedFrames >= 0,
              additionalAudioFinalized ? (configuration.secondarySource != nil && validHash) : secondarySHA256 == nil,
              gaps.count <= 100_000, gaps.allSatisfy({ configuration.mode.sources.contains($0.source) && $0.startFrame >= 0 && $0.endFrame > $0.startFrame && $0.endFrame <= securedFrames && !$0.reason.isEmpty }) else {
            throw AudioFinalizationCode.corruptDocument
        }
    }
}
