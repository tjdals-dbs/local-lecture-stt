import Foundation

enum SpeechDecodingStrategy: String, Codable, Sendable, CaseIterable {
    case standard, accuracy
    var provenance: String { self == .accuracy ? "beam-search-5" : "greedy-best-of-one" }
}

/// The byte budget conservatively fits the pinned native tokenizer's 223-token prompt.
struct SpeechQualityPreferences: Codable, Sendable, Equatable {
    static let standard = try! Self()
    let strategy: SpeechDecodingStrategy
    let vocabulary: String
    init(strategy: SpeechDecodingStrategy = .standard, vocabulary: String = "") throws {
        let text = vocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 180, !text.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t"
        }) else { throw STTEngineError(.invalidConfiguration) }
        self.strategy = strategy; self.vocabulary = text
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(strategy: c.decode(SpeechDecodingStrategy.self, forKey: .strategy),
                      vocabulary: c.decode(String.self, forKey: .vocabulary))
    }
    func hints(context: String = "") throws -> STTDecodingHints? {
        var tail = context
        let budget = min(96, 223 - vocabulary.utf8.count - (vocabulary.isEmpty ? 0 : 1))
        while tail.utf8.count > budget { tail.removeFirst() }
        let text = [vocabulary, tail].filter { !$0.isEmpty }.joined(separator: "\n")
        return text.isEmpty ? nil : try STTDecodingHints(promptText: text)
    }
}
